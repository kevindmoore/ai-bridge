import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../execution/execution.dart';
import '../security/paths.dart';
import 'review_events.dart';
import 'shell_scan.dart';

/// Verification of the audited explanation `superseded_artifact_command`.
///
/// It covers exactly one shape: a Bash command that was meant to write ONE report file, and that the shell refused to
/// parse (so none of it ran), later replaced by a command that wrote the same file successfully from the same inputs.
/// The raw failure stays in the history; the explanation only records why it no longer blocks.
///
/// Nothing is inferred from an exit code. The Bridge requires, from retained evidence it reads itself:
///
/// * the failed event produced nothing but shell parse diagnostics, so no part of it executed;
/// * both commands are fully understood read-only tools plus one output redirection, and write exactly the named file;
/// * the replacement is a later event that exited 0 and reads every input the failed command read;
/// * the report was written inside the execution, after the failure, is valid JSON, and records the sha256 of every
///   input file as it is now, which shows the report consumed those exact bytes;
/// * nothing after the replacement writes, moves or deletes the report or an input, or fails while naming them.
///
/// Any other shape (a test or validator, a command that started running, different inputs, a changed or missing file,
/// a later contradicting event) is refused with the missing fact named.
final _parseDiagnostic = RegExp(
  r'^(?:\((?:eval)\):\d+|(?:-?(?:zsh|bash|sh)):(?: line)? ?\d+): (?:defining function based on alias `\w+\x27|parse error.*|syntax error.*)$',
);

Map<String, Object?> verifySupersededArtifactCommand({
  required Execution e,
  required String root,
  required Map<String, Object?> x,
  required ReviewEvent event,
  required Map<String, String> commands,
  required ReviewEventIndex ix,
  required String? Function(String root, String path) relative,
}) {
  final started = e.startedAt, finished = e.finishedAt;
  if (started == null || finished == null) throw StateError('The execution is not finished.');
  if (event.tool != 'Bash' || event.status != 'error') {
    throw StateError('${event.id} is not a failed shell command, so this explanation does not apply.');
  }
  final failedCommand = commands[event.toolUseId] ?? '';
  if (failedCommand.isEmpty) throw StateError('The command of ${event.id} is not retained; the replacement cannot be compared with it.');

  // 1. The failure is the shell refusing to parse the command, so nothing ran.
  final output = '${ix.fullOutput(event, 0, event.outputChars ?? 0)?['text'] ?? event.output ?? ''}';
  final lines = [for (final l in const LineSplitter().convert(output)) if (l.trim().isNotEmpty && !RegExp(r'^Exit code \d+$').hasMatch(l.trim())) l.trim()];
  if (lines.isEmpty || !lines.every(_parseDiagnostic.hasMatch) || lines.every((l) => !l.contains('parse error'))) {
    throw StateError(
      '${event.id} did not fail with shell parse diagnostics alone (${lines.isEmpty ? 'no output' : lines.take(2).join(' | ')}). '
      'Only a command the shell refused to parse is known to have run nothing; any other failure may have run part of it and cannot be replaced by a later success.',
    );
  }

  // 2. The artifact and the two commands.
  final artifactArg = (x['artifact'] as Map?)?['path'];
  final artifactRel = artifactArg is String ? relative(root, artifactArg) : null;
  if (artifactRel == null || artifactRel.isEmpty) throw StateError('artifact.path (the report the command was meant to write, inside the project) is required.');
  final replacementId = '${(x['replacement'] as Map?)?['event_id'] ?? ''}';
  final replacement = ix.events.where((v) => v.id == replacementId).firstOrNull;
  if (replacement == null) {
    throw StateError('replacement.event_id must name the later successful command that wrote $artifactRel. None is named or it is not an event of ${e.id}.');
  }
  if (replacement.seq <= event.seq) throw StateError('${replacement.id} is not later than ${event.id}.');
  if (replacement.tool != 'Bash' || replacement.status == 'error' || (replacement.exitCode != null && replacement.exitCode != 0)) {
    throw StateError('${replacement.id} is not a successful shell command (status ${replacement.status}, exit ${replacement.exitCode}).');
  }
  final replacementCommand = commands[replacement.toolUseId] ?? '';
  if (replacementCommand.isEmpty) throw StateError('The command of ${replacement.id} is not retained.');

  ({List<String> reads, String? write}) shape(String label, String command) {
    final scan = ShellScan.of(command);
    if (scan.opaque) throw StateError('The command of $label uses shell constructs the Bridge cannot read (eval, backticks or unbalanced quoting), so what it wrote cannot be proven.');
    final unknown = scan.unknown.toSet();
    if (unknown.isNotEmpty) throw StateError('The command of $label runs ${unknown.join(', ')}, which is not a read-only inspection tool; this explanation only covers a report written by hashing and jq.');
    final writes = scan.writes();
    final rels = <String>{};
    for (final w in writes) {
      final r = w.contains(r'$') ? null : relative(root, w);
      if (r == null) throw StateError('The command of $label writes $w, which is unresolved or outside the project.');
      rels.add(_normal(r));
    }
    if (rels.length != 1 || rels.single != _normal(artifactRel)) {
      throw StateError('The command of $label must write exactly $artifactRel and nothing else (it writes ${rels.isEmpty ? 'nothing' : rels.join(', ')}).');
    }
    final reads = <String>{};
    for (final r in scan.reads()) {
      if (r.contains(r'$')) throw StateError('The command of $label reads $r, which is unresolved.');
      final rel = relative(root, r);
      if (rel == null) throw StateError('The command of $label reads $r, which is outside the project.');
      reads.add(_normal(rel));
    }
    // Reading the report back to display it is not consuming an input; a report cannot record its own hash.
    reads.remove(rels.single);
    return (reads: reads.toList()..sort(), write: rels.single);
  }

  final failed = shape(event.id, failedCommand);
  final replaced = shape(replacement.id, replacementCommand);
  if (failed.reads.isEmpty) throw StateError('${event.id} reads no input file, so nothing shows the replacement consumed the same inputs.');
  final missingInputs = failed.reads.where((r) => !replaced.reads.contains(r)).toList();
  if (missingInputs.isNotEmpty) {
    throw StateError('${replacement.id} does not read ${missingInputs.join(', ')}, which ${event.id} read; the replacement used different inputs.');
  }

  // 3. The files as they are now.
  final artifactFile = File(resolveInside(root, artifactRel));
  if (!artifactFile.existsSync()) throw StateError('The report $artifactRel is missing.');
  final modified = artifactFile.lastModifiedSync();
  if (modified.isBefore(started) || modified.isAfter(finished)) throw StateError('$artifactRel was not written inside this execution.');
  final failedAt = DateTime.tryParse(event.ts ?? '');
  if (failedAt != null && modified.isBefore(failedAt)) throw StateError('$artifactRel is older than the failed command, so it is not the replacement\'s output.');
  final bytes = artifactFile.readAsBytesSync();
  final text = utf8.decode(bytes, allowMalformed: true);
  try {
    if (jsonDecode(text) is! Map) throw const FormatException('not an object');
  } on FormatException {
    throw StateError('$artifactRel is not a complete JSON report.');
  }
  final inputs = <Map<String, Object?>>[];
  for (final rel in failed.reads) {
    final f = File(resolveInside(root, rel));
    if (!f.existsSync()) throw StateError('The input $rel is missing.');
    final digest = sha256.convert(f.readAsBytesSync()).toString();
    if (!text.contains(digest)) {
      throw StateError('The report does not record the current sha256 of $rel ($digest). It was changed after the report was written, or the report was produced from different bytes.');
    }
    inputs.add({'path': rel, 'sha256': digest});
  }

  // 4. Nothing later contradicts it.
  final protected = {_normal(artifactRel), ...failed.reads};
  var later = 0;
  for (final v in ix.events) {
    if (v.seq <= replacement.seq) continue;
    later++;
    if (v.tool != 'Bash') {
      final t = '${v.target ?? ''} ${v.input ?? ''}';
      if (const {'Edit', 'Write', 'MultiEdit', 'NotebookEdit'}.contains(v.tool) && protected.any(t.contains)) {
        throw StateError('${v.id} (${v.tool}) changes a file this explanation stands on, after the replacement.');
      }
      continue;
    }
    final command = commands[v.toolUseId];
    if (command == null) continue;
    final scan = ShellScan.of(command);
    final touches = scan.writes().map((w) => relative(root, w)).whereType<String>().map(_normal).where(protected.contains).toList();
    if (touches.isNotEmpty) throw StateError('${v.id} writes, moves or removes ${touches.first} after the replacement.');
    final opaqueOrUnknown = scan.opaque || scan.unknown.isNotEmpty;
    if (opaqueOrUnknown) {
      final named = [
        for (final c in scan.commands)
          for (final a in c.args)
            if (!a.singleQuoted) relative(root, scan.resolve(a.text)),
      ].whereType<String>().map(_normal).where(protected.contains).toList();
      if (named.isNotEmpty) throw StateError('${v.id} runs a command the Bridge cannot read as read-only on ${named.first} after the replacement.');
    }
    if (v.status == 'error' && protected.any((p) => command.contains(p))) {
      throw StateError('${v.id} failed while naming ${protected.firstWhere(command.contains)} after the replacement.');
    }
  }

  return {
    'failed_event': event.id,
    'failed_command_ran_nothing': true,
    'parse_diagnostics': lines,
    'replacement_event': replacement.id,
    'artifact': {'path': _normal(artifactRel), 'sha256': sha256.convert(bytes).toString(), 'bytes': bytes.length},
    'inputs': inputs,
    'later_events_checked': later,
    'raw_history_unchanged': true,
  };
}

String _normal(String path) {
  var p = path;
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  return p;
}
