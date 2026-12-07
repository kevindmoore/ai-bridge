import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../execution/execution.dart';
import '../security/paths.dart';
import 'retained_steps.dart';

/// Immutable capture of retained validator outputs while an execution runs.
///
/// A task may send a later invocation's output to the same file as an earlier one, silently replacing it. The Bridge
/// cannot rewrite the task's commands, but it can stop the loss: every distinct, finished version of a file that a
/// retained-output redirect names (it ends with an exit-status line) is copied once, content-addressed, into the
/// execution's own `retained_outputs/` directory, and an append-only `index.json` records each version's path, hash,
/// modification time and the time the Bridge observed it. A snapshot is never rewritten or deleted by the Bridge.
///
/// Snapshots are evidence that a version existed, written by the Bridge itself; they are not the task's claim. They
/// never change the status of an invocation whose own output was lost before any snapshot existed.
class _Cursor {
  int offset = 0;
  final watched = <String>{};
  // Output (and stderr) file -> its separate exit-status file: complete once that file holds a status.
  final exitOf = <String, String>{};
  final exitFiles = <String>{};
  final seen = <String, String>{}; // file -> "size:mtime" of the last version examined
}

final _cursors = <String, _Cursor>{};

String capturedOutputsDir(Execution e) => '${e.dir}/retained_outputs';

List<Map<String, Object?>> capturedVersions(Execution e) {
  try {
    return (jsonDecode(File('${capturedOutputsDir(e)}/index.json').readAsStringSync()) as List).whereType<Map>().map((x) => x.cast<String, Object?>()).toList();
  } catch (_) {
    return <Map<String, Object?>>[];
  }
}

/// Reads transcript lines appended since the previous call, learns which retained files commands redirect to, and
/// snapshots every new finished version of those files. Returns the number of new snapshots.
int captureRetainedOutputs(Execution e, String root) {
  final cursor = _cursors.putIfAbsent(e.id, _Cursor.new);
  final transcript = File(e.stdoutPath);
  try {
    if (transcript.existsSync()) {
      final length = transcript.lengthSync();
      if (length > cursor.offset) {
        final raf = transcript.openSync();
        try {
          raf.setPositionSync(cursor.offset);
          final bytes = raf.readSync(length - cursor.offset);
          final lastNewline = bytes.lastIndexOf(10);
          if (lastNewline >= 0) {
            cursor.offset += lastNewline + 1;
            for (final line in utf8.decode(bytes.sublist(0, lastNewline), allowMalformed: true).split('\n')) {
              if ((!line.contains('"Bash"') && !line.contains('"run_command"') && !line.contains('"RunCommand"')) || !line.contains('>')) continue;
              try {
                final raw = jsonDecode(line);
                if (raw is Map && raw['event'] == 'step_update') {
                  final step = raw['step_update'];
                  final info = step is Map && step['tool_info'] is Map ? step['tool_info'] as Map : const {};
                  final params = info['parameters'] is Map ? info['parameters'] as Map : const {};
                  final command = params['CommandLine'] ?? params['command'];
                  if (command is String) {
                    for (final s in parseRetainedSteps(command, env: retainedScratchEnv(e)).steps) {
                      _watch(cursor, e, root, s);
                    }
                  }
                  continue;
                }
                for (final item in ((raw['message'] as Map?)?['content'] as List? ?? const []).whereType<Map>()) {
                  final command = (item['input'] as Map?)?['command'];
                  if (item['type'] != 'tool_use' || item['name'] != 'Bash' || command is! String) continue;
                  for (final step in parseRetainedSteps(command, env: retainedScratchEnv(e)).steps) {
                    _watch(cursor, e, root, step);
                  }
                }
              } catch (_) {}
            }
          }
        } finally {
          raf.closeSync();
        }
      }
    }
  } catch (_) {}
  var added = 0;
  for (final relative in cursor.watched.toList()) {
    try {
      final file = File(_pathOf(e, root, relative));
      if (!file.existsSync()) continue;
      final stat = file.statSync();
      final exitKey = cursor.exitOf[relative];
      String? exitStamp;
      if (exitKey != null) {
        // Finished only once its own exit-status file holds a status; re-examined when that file changes.
        try {
          final x = File(_pathOf(e, root, exitKey));
          if (!x.existsSync() || exitStatusValue(x.readAsStringSync()) == null) continue;
          exitStamp = '${x.statSync().modified.microsecondsSinceEpoch}';
        } catch (_) {
          continue;
        }
      }
      final stamp = '${stat.size}:${stat.modified.microsecondsSinceEpoch}:${exitStamp ?? ''}';
      if (cursor.seen[relative] == stamp) continue;
      final bytes = file.readAsBytesSync();
      final text = utf8.decode(bytes, allowMalformed: true);
      final finished = exitKey != null || (cursor.exitFiles.contains(relative) ? exitStatusValue(text) != null : exitStatusLine.hasMatch(text));
      if (!finished) continue; // not finished; examined again when it changes
      cursor.seen[relative] = stamp;
      final digest = sha256.convert(bytes).toString();
      final versions = capturedVersions(e);
      if (versions.any((v) => v['file'] == relative && v['sha256'] == digest && v['mtime'] == stat.modified.toUtc().toIso8601String())) continue;
      final dir = Directory(capturedOutputsDir(e))..createSync(recursive: true);
      final name = '${digest.substring(0, 16)}-${stat.modified.microsecondsSinceEpoch}.txt';
      final target = File('${dir.path}/$name');
      if (target.existsSync()) continue; // immutable: an existing snapshot is never replaced
      target.writeAsBytesSync(bytes, flush: true);
      versions.add({
        'file': relative,
        'sha256': digest,
        'size': bytes.length,
        'mtime': stat.modified.toUtc().toIso8601String(),
        'observed_at': DateTime.now().toUtc().toIso8601String(),
        'snapshot': 'retained_outputs/$name',
      });
      File('${dir.path}/index.json').writeAsStringSync(const JsonEncoder.withIndent(' ').convert(versions), flush: true);
      added++;
    } catch (_) {}
  }
  return added;
}

/// The key a retained file is recorded under: project-relative, or its absolute path inside the execution's own folder
/// (the scratch TMPDIR included); null for anything else, which is never read.
String? retainedKey(Execution e, String root, String file) {
  if (!file.startsWith('/')) return file;
  if (file.startsWith('$root/')) return file.substring(root.length + 1);
  final base = e.dir.endsWith('/') ? e.dir.substring(0, e.dir.length - 1) : e.dir;
  return file.startsWith('$base/') && !file.split('/').contains('..') ? file : null;
}

String _pathOf(Execution e, String root, String key) =>
    key.startsWith('/') ? resolveInside(e.dir, key.substring(e.dir.length + 1)) : resolveInside(root, key);

void _watch(_Cursor cursor, Execution e, String root, RetainedStep step) {
  final out = retainedKey(e, root, step.file);
  if (out == null) return;
  cursor.watched.add(out);
  final exit = step.exitFile == null ? null : retainedKey(e, root, step.exitFile!);
  if (exit == null) return;
  cursor.watched.add(exit);
  cursor.exitFiles.add(exit);
  cursor.exitOf[out] = exit;
  final err = step.errFile == null ? null : retainedKey(e, root, step.errFile!);
  if (err != null) {
    cursor.watched.add(err);
    cursor.exitOf[err] = exit;
  }
}

/// Forgets the in-memory cursor of a finished execution.
void releaseCapture(String executionId) => _cursors.remove(executionId);

/// The snapshot taken of [file] whose modification time falls in [from, until), if the Bridge observed one.
Map<String, Object?>? snapshotBetween(Execution e, String file, DateTime from, DateTime? until) {
  for (final v in capturedVersions(e)) {
    if (v['file'] != file) continue;
    final at = DateTime.tryParse('${v['mtime']}');
    if (at == null || at.isBefore(from) || (until != null && !at.isBefore(until))) continue;
    final path = '${e.dir}/${v['snapshot']}';
    try {
      if (sha256.convert(File(path).readAsBytesSync()).toString() == v['sha256']) return {...v, 'path': path};
    } catch (_) {}
  }
  return null;
}
