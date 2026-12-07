import 'dart:convert';
import 'dart:io';

/// Deleting a run's own scratch files during the run (2026-11-23).
///
/// The permission policy denies `rm -rf` everywhere, and Claude Code's deny rules always win over allow rules, so a run
/// could not tidy its own TMPDIR. `bridge_test scratch-clean <paths...>` deletes files and folders strictly INSIDE the
/// execution's own scratch folder (`<state>/executions/<id>/tmp`) and nothing else:
/// - the execution must be the one the Bridge started this process for, and still active (its `meta.json`);
/// - each path is resolved (relative to the current directory) and its parent's real path must lie inside the real
///   scratch folder; the scratch folder itself, anything outside it, and `..` tricks are refused;
/// - a symbolic link is removed as a link and never followed.
/// Every refusal is reported; deletion elsewhere stays denied.
class ScratchCleanResult {
  ScratchCleanResult(this.deleted, this.refused);
  final List<String> deleted;
  final Map<String, String> refused;
  bool get ok => refused.isEmpty;
}

/// The scratch folder of [executionId] in [stateDir], when that execution exists and is still running; else why not.
({String? scratch, String? problem}) activeScratch(String stateDir, String executionId) {
  if (!RegExp(r'^exec_[A-Za-z0-9_]+$').hasMatch(executionId)) {
    return (scratch: null, problem: 'not a Bridge execution id');
  }
  final dir = '$stateDir/executions/$executionId';
  try {
    final meta = jsonDecode(File('$dir/meta.json').readAsStringSync());
    final state = meta is Map ? '${meta['state']}' : '';
    if (!const {'queued', 'running', 'finalizing'}.contains(state)) {
      return (scratch: null, problem: 'execution $executionId is not running ($state)');
    }
  } catch (_) {
    return (scratch: null, problem: 'execution $executionId is unknown');
  }
  final scratch = Directory('$dir/tmp');
  if (!scratch.existsSync() || FileSystemEntity.isLinkSync(scratch.path)) {
    return (scratch: null, problem: 'the scratch folder of $executionId is missing or is a link');
  }
  return (scratch: scratch.resolveSymbolicLinksSync(), problem: null);
}

ScratchCleanResult cleanScratch(List<String> paths, {required String scratch, String? cwd}) {
  final deleted = <String>[];
  final refused = <String, String>{};
  final base = cwd ?? Directory.current.path;
  for (final raw in paths) {
    if (raw.trim().isEmpty) continue;
    final absolute = raw.startsWith('/') ? raw : '$base/$raw';
    final segments = absolute.split('/');
    if (segments.contains('..')) {
      refused[raw] = 'a path with ".." is never deleted';
      continue;
    }
    final name = segments.lastWhere((s) => s.isNotEmpty && s != '.', orElse: () => '');
    final parentPath = absolute.substring(0, absolute.lastIndexOf('/$name'));
    String parent;
    try {
      parent = Directory(parentPath.isEmpty ? '/' : parentPath).resolveSymbolicLinksSync();
    } on FileSystemException {
      refused[raw] = 'its folder does not exist';
      continue;
    }
    final target = '$parent/$name';
    if (name.isEmpty || !(parent == scratch || parent.startsWith('$scratch/'))) {
      refused[raw] = 'outside this run\'s scratch folder ($scratch); only files inside it can be deleted';
      continue;
    }
    final type = FileSystemEntity.typeSync(target, followLinks: false);
    try {
      switch (type) {
        case FileSystemEntityType.notFound:
          refused[raw] = 'not found';
          continue;
        case FileSystemEntityType.link:
          Link(target).deleteSync();
        case FileSystemEntityType.directory:
          // Dart's recursive delete removes links inside as links; it never follows them.
          Directory(target).deleteSync(recursive: true);
        default:
          File(target).deleteSync();
      }
      deleted.add(target);
    } on FileSystemException catch (e) {
      refused[raw] = 'could not be deleted (${e.osError?.message ?? e.message})';
    }
  }
  return ScratchCleanResult(deleted, refused);
}
