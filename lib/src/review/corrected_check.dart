import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../execution/execution.dart';
import '../security/paths.dart';
import 'evidence_explanations.dart' show changedPaths, inlineScriptCanWrite;
import 'review_events.dart';

/// A failed read-only diagnostic that combines shell commands with one inline script, replaced by a corrected
/// standalone check.
///
/// The original is read-only shell commands (`cd`, `ls`, `stat`, `date`, …) followed, as the command's LAST part, by one
/// inline script (`python3 - <<'TAG' … TAG`) that crashed in its own code (its traceback names only `<stdin>`). Its exit
/// status is the script's, so the failure is the script's. The files the script opens are its inputs.
///
/// A corrected standalone check resolves it when the Bridge verifies, from retained evidence:
///
/// * it is one call that runs only a script: `python3 - <<'TAG' … TAG` alone, or `python3 <project file>.py`, never
///   combined with other commands, piped, redirected or followed by a status echo;
/// * it succeeded (the Bridge observed exit 0) and printed output with no traceback;
/// * its script is read-only and reads every input of the original script;
/// * every input still has the content the original read: last written before the original diagnostic ran (by the
///   original itself or earlier) and changed by no run since (each input's sha256 and time are bound, so a later change
///   makes the resolution lapse).
///
/// The shell commands before the original script are not re-verified (they did not fail); the original failure stays in
/// the raw history and the audit. Any other shape, a replacement reading other files, or an unverified result is refused.
class ScriptDiagnostic {
  ScriptDiagnostic(this.head, this.interpreter, this.body, this.inputs);

  /// The shell commands before the inline script ('' when there are none).
  final String head;
  final String interpreter;

  /// The inline script's own text.
  final String body;

  /// Project-relative files the script opens, sorted.
  final List<String> inputs;
}

final _invocation = RegExp(r'''^[ \t]*(python3?)[ \t]+-[ \t]*<<-?[ \t]*(['"]?)(\w+)\2[ \t]*$''', multiLine: true);

/// Read-only tools the shell part before an inline script may use.
const _readOnlyShell = {'cd', 'ls', 'stat', 'date', 'cat', 'head', 'tail', 'wc', 'grep', 'shasum', 'sha256sum', 'echo', 'printf', 'pwd', 'file', 'du', 'test', 'true'};

/// [command] as shell commands plus one final inline script, or null when it has another shape.
ScriptDiagnostic? scriptDiagnosticOf(String command, String root) {
  final all = _invocation.allMatches(command).toList();
  if (all.length != 1) return null;
  final m = all.single;
  final tag = m.group(3)!;
  final rest = command.substring(m.end);
  final end = RegExp('^${RegExp.escape(tag)}[ \\t]*\$', multiLine: true).firstMatch(rest);
  if (end == null || rest.substring(end.end).trim().isNotEmpty) return null;
  final body = rest.substring(0, end.start).replaceFirst(RegExp(r'^\r?\n'), '');
  final head = command.substring(0, m.start).trim().replaceFirst(RegExp(r'(;|&&)$'), '').trim();
  return ScriptDiagnostic(head, m.group(1)!, body, scriptInputs(body, root));
}

/// Project files named as string literals in [script] that exist: the inputs it reads.
List<String> scriptInputs(String script, String root) {
  final out = <String>{};
  for (final m in RegExp(r'''['"]([^'"\n]+)['"]''').allMatches(script)) {
    final p = _relative(root, m.group(1)!);
    if (p == null || !p.contains('.') && !p.contains('/')) continue;
    try {
      if (File(resolveInside(root, p)).existsSync()) out.add(p);
    } catch (_) {}
  }
  return out.toList()..sort();
}

String? _relative(String root, String path) {
  final r = root.endsWith('/') ? root : '$root/';
  final p = path.startsWith(r) ? path.substring(r.length) : path;
  if (p.isEmpty || p.startsWith('/') || p.split('/').contains('..')) return null;
  return p;
}

/// Why the shell part [head] is not read-only, or null.
String? _headProblem(String head, String root) {
  if (head.isEmpty) return null;
  if (head.contains(r'$(') || head.contains('`')) return 'The shell commands before the script use command substitution.';
  final stripped = head.replaceAll(RegExp(r"'[^']*'"), "''").replaceAll(RegExp(r'"[^"]*"'), '""');
  for (final m in RegExp(r'(\d?)>>?\s*(\S+)').allMatches(stripped)) {
    final target = m.group(2)!;
    if (target == '/dev/null' || target.startsWith('&')) continue;
    return 'The shell commands before the script write to $target.';
  }
  for (final part in stripped.split(RegExp(r'\|\||&&|[;|\n]'))) {
    final words = part.trim().split(RegExp(r'\s+'));
    if (words.first.isEmpty) continue;
    if (!_readOnlyShell.contains(words.first)) return 'The shell commands before the script run ${words.first}, which is not a read-only tool.';
    if (words.first == 'cd' &&
        (words.length < 2 || words[1].replaceAll(RegExp('[\'"]'), '').replaceFirst(RegExp(r'/$'), '') != root.replaceFirst(RegExp(r'/+$'), ''))) {
      return 'The shell commands before the script change directory away from the project root, so its relative inputs are not the project\'s.';
    }
  }
  return null;
}

/// The script a standalone replacement [command] runs (inline body, or the text of its `python3 <file>.py`) and its
/// file, or the reason it is not one standalone script call.
({String? script, String? file, String? problem}) _standalone(String command, String root) {
  final r = RegExp.escape(root.replaceFirst(RegExp(r'/+$'), ''));
  final trimmed = command.trim().replaceFirst(RegExp('^cd\\s+[\'"]?$r/?[\'"]?\\s*(;|&&)\\s*'), '');
  final inline = scriptDiagnosticOf(trimmed, root);
  if (inline != null) {
    if (inline.head.isNotEmpty) return (script: null, file: null, problem: 'It combines the script with other commands (${_clip(inline.head)}); only the script alone is one verified result.');
    return (script: inline.body, file: null, problem: null);
  }
  if (RegExp(r'python3?\s+-\s*<<').hasMatch(trimmed)) {
    return (script: null, file: null, problem: 'It combines the script with other commands, a pipe or a redirect; only the script alone is one verified result.');
  }
  final m = RegExp(r'^python3?\s+([A-Za-z0-9_./-]+\.py)(\s+[^|;&<>`$]*)?$').firstMatch(trimmed);
  if (m == null) return (script: null, file: null, problem: 'It is not one standalone script call (`python3 - <<\'TAG\' … TAG` alone, or `python3 <project file>.py`); a combined, piped or redirected command is not one verified result.');
  final rel = _relative(root, m.group(1)!);
  if (rel == null) return (script: null, file: null, problem: 'Its script ${m.group(1)} is outside the project, so it is not retained.');
  final f = File(resolveInside(root, rel));
  if (!f.existsSync()) return (script: null, file: null, problem: 'Its script $rel is no longer retained.');
  return (script: f.readAsStringSync(), file: rel, problem: null);
}

String _clip(String s) {
  final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length > 120 ? '${one.substring(0, 120)}…' : one;
}

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// Why the failed [target] event of [original] is not a read-only diagnostic whose inline script crashed in its own code,
/// or null. [command] is its full retained command, [output] its full retained output.
String? scriptCrashProblem(ReviewEvent target, String command, String output, String root) {
  final d = scriptDiagnosticOf(command, root);
  // An inline script on its own is re-run as itself (a substitute script is not the original command); only a
  // diagnostic that combined shell commands with its script is replaced by the script alone, corrected.
  if (d == null || d.head.isEmpty) return '${target.id} is not shell commands followed by one inline script as its last part.';
  if (target.status != 'error') return '${target.id} did not fail.';
  final head = _headProblem(d.head, root);
  if (head != null) return head;
  if (inlineScriptCanWrite(d.body)) return 'The inline script of ${target.id} can write or delete files; only a read-only diagnostic can be replaced.';
  final frames = RegExp(r'File "([^"]*)"').allMatches(output).map((m) => m.group(1)!).toList();
  if (!output.contains('Traceback (most recent call last)') || frames.isEmpty || frames.any((f) => f != '<stdin>' && f != '<string>')) {
    return 'The failure of ${target.id} is not confined to its inline script (no traceback naming only <stdin>).';
  }
  if (d.inputs.isEmpty) return 'The inline script of ${target.id} names no retained project file it reads.';
  return null;
}

/// Verifies that [replacement] (an event of [run], with its full [command] and [output]) is a corrected standalone check
/// of the failed diagnostic [target] of [original]. [chain] is every run from the original's first verification run up to
/// [run] (empty when [run] is [original]). Returns `valid`, `problems` and the `facts` it stands on. Only reads.
Map<String, Object?> verifyCorrectedStandaloneCheck({
  required Execution original,
  required ReviewEvent target,
  required String targetCommand,
  required String targetOutput,
  required Execution run,
  required ReviewEvent replacement,
  required String command,
  required String output,
  required String root,
  List<Execution> chain = const [],
}) {
  final problems = <String>[];
  final crash = scriptCrashProblem(target, targetCommand, targetOutput, root);
  if (crash != null) return {'valid': false, 'problems': [crash], 'facts': const <String, Object?>{}};
  final d = scriptDiagnosticOf(targetCommand, root)!;
  if (run.id == original.id && replacement.seq <= target.seq) problems.add('${replacement.id} ran before ${target.id}; only a later check can replace it.');
  if (replacement.tool != 'Bash' || replacement.status == 'error' || (replacement.exitCode ?? 0) != 0) {
    problems.add('${replacement.id} in ${run.id} did not succeed.');
  }
  if (output.contains('Traceback (most recent call last)')) problems.add('${replacement.id} in ${run.id} printed a traceback.');
  if (output.trim().isEmpty) problems.add('${replacement.id} in ${run.id} printed nothing, so it reproduces no result.');
  final s = _standalone(command, root);
  Map<String, Object?>? scriptFact;
  if (s.problem != null) {
    problems.add('${replacement.id} in ${run.id}: ${s.problem}');
  } else {
    if (inlineScriptCanWrite(s.script!)) problems.add('${replacement.id} in ${run.id} can write or delete files; a corrected check must only read.');
    final read = scriptInputs(s.script!, root).toSet();
    final missing = d.inputs.where((i) => !read.contains(i)).toList();
    if (missing.isNotEmpty) problems.add('${replacement.id} in ${run.id} does not read the original inputs ${missing.join(', ')}, so it is not the same check.');
    scriptFact = {
      if (s.file != null) 'path': s.file,
      'sha256': _sha(utf8.encode(s.script!)),
      'reads': (read.toList()..sort()),
    };
  }
  // The inputs must hold what the original read: last written before the original diagnostic ran (by the original
  // itself or earlier), and changed by no verification run since.
  final inputs = <Map<String, Object?>>[];
  final readAt = target.ts == null ? null : DateTime.tryParse(target.ts!);
  if (readAt == null) problems.add('The time ${target.id} ran is not retained, so the content it read cannot be bound.');
  for (final path in d.inputs) {
    try {
      final f = File(resolveInside(root, path));
      if (!f.existsSync()) {
        problems.add('The original input $path is no longer retained.');
        continue;
      }
      final touched = [for (final x in chain) if (changedPaths(x).contains(path)) x.id];
      if (touched.isNotEmpty) problems.add('${touched.join(', ')} changed the original input $path, so the replacement did not read what the original read.');
      final modified = f.lastModifiedSync();
      if (readAt != null && modified.isAfter(readAt)) {
        problems.add('The original input $path was modified at ${modified.toUtc().toIso8601String()}, after ${target.id} read it (${readAt.toUtc().toIso8601String()}).');
      }
      inputs.add({'path': path, 'sha256': _sha(f.readAsBytesSync()), 'modified_at': modified.toUtc().toIso8601String()});
    } on FileSystemException catch (error) {
      problems.add('The original input $path is unreadable (${error.message}).');
    } on ArgumentError catch (error) {
      problems.add('The original input $path is not allowed: ${error.message}');
    }
  }
  if (problems.isNotEmpty) return {'valid': false, 'problems': problems, 'facts': const <String, Object?>{}};
  return {
    'valid': true,
    'problems': const <String>[],
    'facts': {
      'original_event': target.id,
      'original_failure': 'inline_script_crash',
      'original_command_sha256': _sha(utf8.encode(targetCommand)),
      'shell_part_not_reverified': d.head.isEmpty ? null : _clip(d.head),
      'inputs': inputs,
      'match': 'corrected_standalone_check',
      'replacement': {
        'execution': run.id,
        'event_id': replacement.id,
        'command_sha256': _sha(utf8.encode(command)),
        'output_sha256': _sha(utf8.encode(output)),
        'script': scriptFact,
      },
    },
  };
}

/// The latest event of [run] that is a successful standalone script call reading every input of [d]: the candidate
/// corrected check (verification alone decides).
ReviewEvent? correctedCheckCandidate(ScriptDiagnostic d, ReviewEventIndex runIx, Map<String, String> commands, String root, {int afterSeq = 0}) {
  for (final ev in runIx.events.reversed) {
    if (ev.seq <= afterSeq || ev.tool != 'Bash' || ev.status == 'error') continue;
    final c = commands[ev.toolUseId];
    if (c == null) continue;
    final s = _standalone(c, root);
    if (s.problem != null) continue;
    final read = scriptInputs(s.script!, root).toSet();
    if (d.inputs.every(read.contains)) return ev;
  }
  return null;
}
