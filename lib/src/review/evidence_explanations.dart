import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../execution/execution.dart';
import '../monitor/monitor_classify.dart' show validationKind;
import '../monitor/monitor_outcomes.dart' show analyzerCovers;
import '../monitor/monitor_test_artifacts.dart' show reportIdentities;
import '../security/paths.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'lineage.dart' show isFinishedWork;
import 'baseline_comparison.dart';
import 'probe_supersession.dart';
import 'retained_steps.dart' show exitStatusLine;
import 'superseded_command.dart';
import 'review_events.dart';

/// Audited explanations that bind one exact recorded problem to retained supporting evidence.
///
/// An explanation never rewrites the raw history and never asserts that something does not matter. It is a record of
/// facts the Bridge independently verifies at the moment it is made and re-verifies every time it is applied, so a
/// changed or removed artifact makes it lapse and the problem blocks again. Two kinds exist:
///
/// * `baseline_unchanged` - a failed retained check whose complete output equals the output of a baseline run made
///   before this execution started, where no file the failure names was changed by this execution.
/// * `exploratory_superseded` - a failed one-off inspection (an inline script, not a project check) that only read
///   files, crashed in its own inline code, and whose inputs were later consumed by retained, hash-bound artifacts
///   while Bridge-verified checks passed.
///
/// * `superseded_probe` - a deliberate pre-fix probe test, run red to demonstrate a defect and then removed, whose exact cases
///   are paired with regression tests that a later verified run passed ([verifySupersededProbe]).
///
/// * `superseded_artifact_command` - a report-writing shell command the shell refused to parse (so none of it ran), later
///   replaced by a successful command that wrote the same report from the same inputs ([verifySupersededArtifactCommand]).
///
/// * `owner_marked_covered` - the OWNER's own statement, from the Monitor, that a failed check is covered by a later passing
///   check of the same run that the Bridge could not match by scope itself (2026-11-24). The Bridge records who and when and
///   verifies that the named later check exists in the same execution, came after the failure, passed, and is of the same
///   kind (and, for an analyzer failure, the same analyzer family). The raw results are unchanged; the owner's judgment is
///   recorded as such and is never presented as the Bridge's own match.
///
/// Verified failures of project checks, test failures and any error shape not listed here cannot be explained away.
const explanationKinds = ['baseline_unchanged', 'exploratory_superseded', 'superseded_probe', 'superseded_artifact_command', 'baseline_report_unchanged', 'baseline_findings_unchanged', 'removed_exploratory_probe', 'post_check_stream_interruption', 'owner_marked_covered'];

/// The failed check [eventId] (with [step] for a retained step) of [checks] that has no resolution, or null.
Map<String, Object?>? openFailedCheck(List<Map<String, Object?>> checks, String eventId, String? step) => checks
    .where((c) => 'ev_${c['seq']}' == eventId && c['step'] == step && c['resolution'] == null && const ['failed', 'command_error'].contains(c['status']))
    .firstOrNull;

/// The later checks of the same run that could cover [failed] in the owner's judgment: passed, after it, the same kind, and
/// for an analyzer failure an analyzer run of the same family. Earliest first.
///
/// [sameFiles] (2026-11-25, for what is OFFERED to the owner): when the failed analyzer run named its failing files, only a
/// later pass that analyzed those files may be offered; a pass of other files is never presented as covering them. Without
/// a complete listing the files are unknown and the owner judges. Re-verifying an owner's recorded mark keeps the rule it
/// was recorded under (false), so a decision already recorded is never silently reinterpreted.
List<Map<String, Object?>> laterPassingChecksOfSameKind(List<Map<String, Object?>> checks, Map<String, Object?> failed, {bool sameFiles = false}) {
  final analyzer = failed['analyzer'] as Map?;
  final failing = analyzer != null && analyzer['status'] == 'failed';
  return [
    for (final c in checks)
      if (c['status'] == 'passed' &&
          c['negative_control'] == null &&
          (c['seq'] as int) > (failed['seq'] as int) &&
          c['kind'] == failed['kind'] &&
          (!failing || (c['analyzer'] is Map && (c['analyzer'] as Map)['family'] == analyzer['family'] && (c['analyzer'] as Map)['status'] == 'passed')) &&
          (!sameFiles || failingFilesUnknown(failed) || (c['analyzer'] is Map && analyzerCovers(analyzer!, c['analyzer'] as Map))))
        c,
  ]..sort((a, b) => (a['seq'] as int).compareTo(b['seq'] as int));
}

/// Whether [failed] is an analyzer failure whose failing files the Bridge does not know (no complete issue listing), so
/// whether a later pass analyzed the same files cannot be verified and is left to the owner's judgment.
bool failingFilesUnknown(Map<String, Object?> failed) {
  final analyzer = failed['analyzer'] as Map?;
  final files = analyzer?['failing_files'];
  return analyzer == null || files is! List || files.isEmpty;
}

String _file(Execution e) => '${e.dir}/evidence_explanations.json';

List<Map<String, Object?>> readExplanations(Execution e) {
  final f = File(_file(e));
  if (!f.existsSync()) return const [];
  try {
    return [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
  } catch (_) {
    return const [];
  }
}

void appendExplanation(Execution e, Map<String, Object?> record) {
  appendExplanationOnce(e, record, (_) => false);
}

/// Appends [record] unless a recorded explanation already satisfies [same], atomically across processes and callers:
/// two simultaneous requests for the same explanation leave exactly one. Returns the stored record and whether this call
/// added it. An unreadable explanations file is reported, never replaced.
({Map<String, Object?> record, bool added}) appendExplanationOnce(Execution e, Map<String, Object?> record, bool Function(Map<String, Object?>) same) =>
    StateLock.run('${_file(e)}.lock', () {
      final f = File(_file(e));
      var all = <Map<String, Object?>>[];
      if (f.existsSync()) {
        try {
          all = [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
        } catch (_) {
          throw StateError('The recorded explanations of ${e.id} are unreadable; nothing was added so they are not overwritten.');
        }
      }
      final prior = all.where((x) => x['id'] == record['id'] || same(x)).firstOrNull;
      if (prior != null) return (record: prior, added: false);
      writeAtomic(f.path, const JsonEncoder.withIndent('  ').convert([...all, record]));
      return (record: record, added: true);
    });

/// The command text of every Bash call, by tool-use id.
Map<String, String> executionCommands(Execution e) {
  final commands = <String, String>{};
  for (final line in File(e.stdoutPath).readAsLinesSync()) {
    try {
      final raw = jsonDecode(line);
      for (final item in ((raw['message'] as Map?)?['content'] as List? ?? const []).whereType<Map>()) {
        if (item['type'] == 'tool_use' && item['name'] == 'Bash' && (item['input'] as Map?)?['command'] is String) {
          commands['${item['id']}'] = (item['input'] as Map)['command'] as String;
        }
      }
    } catch (_) {}
  }
  return commands;
}

Set<String> changedPaths(Execution e) {
  final f = File(e.diffPath);
  if (!f.existsSync()) throw StateError('The execution\'s change record is missing, so unchanged scope cannot be verified.');
  return {
    for (final m in RegExp(r'^diff --git a/(.+?) b/(.+)$', multiLine: true).allMatches(f.readAsStringSync())) ...[m.group(1)!, m.group(2)!],
  };
}

/// A failed run's output reduced to what identifies the failure: progress counters, durations, build-hook chatter and the
/// exit line are removed, and the remaining lines compared as a set.
Set<String> failureSignature(String output) => {
  for (final line in const LineSplitter().convert(output.replaceAll('Running build hooks...', '')))
    if (line.trim().isNotEmpty && !exitStatusLine.hasMatch(line.trim()))
      line.replaceFirst(RegExp(r'^\d+:\d+ \+\d+( -\d+)?( ~\d+)?: '), '').replaceAll(RegExp(r'\(ran in [0-9.]+s\)'), '').trim(),
}..remove('');

/// Where an explanation may read retained evidence (2026-11-25): a file inside the project; a file in this execution's own
/// folder (where a run's wrapper writes `<label>.out`/`<label>.exit`); or a retained file of an EARLIER execution of the same
/// project in the Bridge's own executions store (the parent of [Execution.dir]), named by its absolute path or as
/// `exec_<id>/<path>`. Never through a link, never `..`, never another project's execution, never anywhere else. Whether a
/// file was written before this execution started is checked by the caller.
String evidencePath(Execution e, String root, String raw) {
  final store = File(e.dir).parent.path;
  final project = root.endsWith('/') ? root : '$root/';
  if (!raw.startsWith('/') && !raw.startsWith('exec_')) return resolveInside(root, raw);
  if (raw.startsWith(project)) return resolveInside(root, raw.substring(project.length));
  final path = raw.startsWith('/') ? raw : '$store/$raw';
  if (path.split('/').any((s) => s == '..' || s == '.') || !path.startsWith('$store/')) {
    throw StateError('"$raw" is neither inside the project nor a retained file of an execution of ${e.projectId} in the Bridge\'s executions store ($store).');
  }
  final id = path.substring(store.length + 1).split('/').first;
  final folder = '$store/$id';
  if (id != e.id) {
    final Object? owner;
    try {
      owner = (jsonDecode(File('$folder/meta.json').readAsStringSync()) as Map)['project_id'];
    } on Object {
      throw StateError('"$raw" is not inside a recorded execution of the Bridge\'s executions store.');
    }
    if (owner != e.projectId) throw StateError('"$raw" belongs to an execution of another project ($owner), not ${e.projectId}.');
  }
  if (FileSystemEntity.isLinkSync(folder) || FileSystemEntity.isLinkSync(path)) throw StateError('"$raw" is a link; retained evidence is never read through a link.');
  if (!File(path).existsSync()) throw StateError('"$raw" does not exist.');
  return path;
}

({String text, int exit, String sha256, DateTime modified}) _retained(Execution e, String root, String relative) {
  final path = evidencePath(e, root, relative);
  final f = File(path);
  final bytes = f.readAsBytesSync();
  final content = utf8.decode(bytes, allowMalformed: true);
  final exit = exitStatusLine.firstMatch(content);
  if (exit == null) throw StateError('$relative has no exit-status line');
  return (text: content.substring(0, exit.start), exit: int.parse(exit.group(1)!), sha256: sha256.convert(bytes).toString(), modified: f.lastModifiedSync());
}

/// The complete output and exit status of the retained validator check [check] exactly as the Bridge verified them when it
/// classified it: the status from the file's own exit-status line, or from its separate exit-status file, which must still
/// hold the status classified, beside output that is still the bytes classified.
({String text, int exit, String sha256, DateTime modified}) _checkRetained(Execution e, String root, Map<String, Object?> check) {
  final relative = '${check['retained_file']}';
  final exitFile = check['retained_exit_file'];
  if (exitFile == null) return _retained(e, root, relative);
  final f = File(evidencePath(e, root, relative));
  final bytes = f.readAsBytesSync();
  final digest = sha256.convert(bytes).toString();
  if (check['retained_sha256'] != null && check['retained_sha256'] != digest) throw StateError('$relative changed after the Bridge classified it.');
  final code = int.tryParse(File(evidencePath(e, root, '$exitFile')).readAsStringSync().trim());
  if (code == null || code != check['exit_code']) throw StateError('The exit-status file $exitFile no longer holds the status the Bridge verified (${check['exit_code']}).');
  return (text: utf8.decode(bytes, allowMalformed: true), exit: code, sha256: digest, modified: f.lastModifiedSync());
}

/// [command] without a leading change of directory into the project root itself (`cd <root> &&` or `cd <root>;`).
String _withoutRootCd(String command, String root) {
  final r = RegExp.escape(root.replaceFirst(RegExp(r'/+$'), ''));
  return command.replaceFirst(RegExp('^cd\\s+[\'"]?$r/?[\'"]?\\s*(?:&&|;)\\s*'), '');
}

String? _projectRelative(String root, String path) {
  if (!path.startsWith('/')) return path;
  final prefix = root.endsWith('/') ? root : '$root/';
  return path.startsWith(prefix) ? path.substring(prefix.length) : null;
}

/// Verifies [x] against the execution's current retained evidence. Returns the facts it stands on (`facts`) or the
/// reasons it does not hold (`problems`). Pure with respect to the execution: it only reads.
Map<String, Object?> verifyExplanation(Execution e, String root, Map<String, Object?> x, List<Map<String, Object?>> checks, ReviewEventIndex ix) {
  final problems = <String>[];
  final facts = <String, Object?>{};
  try {
    final kind = x['kind'];
    final target = (x['target'] as Map?) ?? const {};
    final eventId = '${target['event_id']}';
    final step = target['step'] as String?;
    final event = ix.events.where((v) => v.id == eventId).firstOrNull;
    if (event == null) throw StateError('$eventId is not an event of ${e.id}.');
    final started = e.startedAt, finished = e.finishedAt;
    if (started == null || finished == null || isActive(e.state) || !isFinishedWork(e)) throw StateError('The execution is not finished.');
    final changed = changedPaths(e);
    if (kind == 'baseline_unchanged') {
      final check = checks.where((c) => 'ev_${c['seq']}' == eventId && c['step'] == step && c['retained_file'] != null).firstOrNull;
      if (check == null) throw StateError('$eventId${step == null ? '' : ' step $step'} is not a failed check with a retained output file; only a retained output can be compared with a baseline.');
      if (check['status'] != 'failed') throw StateError('The target is ${check['status']}, not a failed check.');
      final current = _checkRetained(e, root, check);
      if (current.exit == 0) throw StateError('The target\'s retained output reports success.');
      final basePath = '${(x['baseline'] as Map?)?['path'] ?? ''}'.trim();
      if (basePath.isEmpty) throw StateError('A baseline output file is required: inside the project, or a retained file of an earlier execution of ${e.projectId}.');
      // The baseline's own exit status: its exit-status line, else its separate exit-status file (baseline.exit_path, or the
      // `<label>.exit` beside a retained `<label>.out`), else the target's verified status when the baseline is byte-for-byte
      // the target's complete output (the same failure).
      final baseExtra = <String, Object?>{};
      final ({String text, int exit, String sha256, DateTime modified}) base;
      final baseFile = File(evidencePath(e, root, basePath));
      final baseBytes = baseFile.readAsBytesSync();
      final baseContent = utf8.decode(baseBytes, allowMalformed: true);
      if (!baseFile.lastModifiedSync().isBefore(started)) throw StateError('The baseline output was written at ${baseFile.lastModifiedSync().toUtc().toIso8601String()}, not before this execution started (${started.toUtc().toIso8601String()}).');
      final sibling = baseFile.path.endsWith('.out') ? '${baseFile.path.substring(0, baseFile.path.length - 4)}.exit' : null;
      if (exitStatusLine.hasMatch(baseContent)) {
        base = _retained(e, root, basePath);
      } else {
        final exitArg = (x['baseline'] as Map?)?['exit_path'] ?? (sibling != null && File(sibling).existsSync() ? sibling : null);
        final digest = sha256.convert(baseBytes).toString(), modified = baseFile.lastModifiedSync();
        if (exitArg != null) {
          final exitRel = '$exitArg'.trim();
          if (exitRel.isEmpty || exitRel == basePath) throw StateError('baseline.exit_path must be a separate exit-status file.');
          final exitFile = File(evidencePath(e, root, exitRel));
          if (!exitFile.lastModifiedSync().isBefore(started)) throw StateError('The baseline exit-status file was written at ${exitFile.lastModifiedSync().toUtc().toIso8601String()}, not before this execution started (${started.toUtc().toIso8601String()}).');
          final exitBytes = exitFile.readAsBytesSync();
          final code = int.tryParse(utf8.decode(exitBytes, allowMalformed: true).trim());
          if (code == null) throw StateError('The baseline exit-status file $exitRel does not hold a single integer.');
          base = (text: baseContent, exit: code, sha256: digest, modified: modified);
          baseExtra.addAll({'baseline_exit_path': exitRel, 'baseline_exit_sha256': sha256.convert(exitBytes).toString()});
        } else if (baseContent == current.text) {
          base = (text: baseContent, exit: current.exit, sha256: digest, modified: modified);
          baseExtra['baseline_exit_basis'] = 'byte_identical_to_verified_target_output';
        } else {
          throw StateError('$basePath has no exit-status line. Name its separate exit-status file (baseline.exit_path), or a baseline whose complete output is byte-for-byte the target\'s verified failing output.');
        }
      }
      if (!base.modified.isBefore(started)) throw StateError('The baseline output was written at ${base.modified.toUtc().toIso8601String()}, not before this execution started (${started.toUtc().toIso8601String()}).');
      if (base.exit == 0) throw StateError('The baseline output reports success, so it does not show the failure already existed.');
      final a = failureSignature(current.text), b = failureSignature(base.text);
      if (a.isEmpty || a.length != b.length || !a.containsAll(b)) {
        throw StateError('The failure output differs from the baseline: ${a.difference(b).length} line(s) are new and ${b.difference(a).length} baseline line(s) are absent.');
      }
      final named = <String>{
        for (final m in RegExp(r'[A-Za-z0-9_./-]+\.dart').allMatches(current.text)) ?_projectRelative(root, m.group(0)!),
      };
      final touched = named.where(changed.contains).toList()..sort();
      if (touched.isNotEmpty) throw StateError('This execution changed files the failure names: ${touched.take(5).join(', ')}.');
      facts.addAll({
        'baseline_path': basePath,
        'baseline_sha256': base.sha256,
        'baseline_written_at': base.modified.toUtc().toIso8601String(),
        'target_sha256': current.sha256,
        'named_files': (named.toList()..sort()),
        'named_files_changed_by_execution': 0,
        'signature_lines': a.length,
        ...baseExtra,
      });
    } else if (kind == 'exploratory_superseded') {
      if (event.status != 'error') throw StateError('$eventId did not fail.');
      final command = executionCommands(e)[event.toolUseId] ?? '';
      if (command.isEmpty) throw StateError('The command of $eventId is not retained.');
      if (validationKind(command) != null || checks.any((c) => c['seq'] == event.seq)) throw StateError('$eventId is a validation check; a failed check is resolved by later verified evidence or a baseline, never explained away.');
      final hereDoc = RegExp(r'<<-?\s*[\x27"]?(\w+)[\x27"]?').firstMatch(command);
      final output = '${ix.fullOutput(event, 0, event.outputChars ?? 0)?['text'] ?? event.output ?? ''}';
      final String body;
      // A script that crashed before any line that could write: how far it ran, and the directories its shell made.
      int? ranThrough;
      final directories = <String>[];
      if (hereDoc == null) {
        requireReadOnlyJqInspection(command, output, event.exitCode);
        body = command;
      } else {
        final head = command.substring(0, hereDoc.start);
        final script = command.substring(hereDoc.start);
        final frameLines = RegExp(r'File "([^"]*)", line (\d+)').allMatches(output).toList();
        final frames = [for (final m in frameLines) m.group(1)!];
        if (!output.contains('Traceback (most recent call last)') || frames.isEmpty || frames.any((f) => f != '<stdin>' && f != '<string>')) {
          throw StateError('The failure is not confined to the inline script (its traceback names project or library code), so it cannot be attributed to the inspection alone.');
        }
        if (inlineScriptCanWrite(script)) {
          // Python runs the script top to bottom, so only the lines up to the furthest line of its traceback ran (anything a
          // frame called is defined above that line). The script still counts as an inspection when those lines hold no
          // write, no dynamic code and import only the standard library: what ran could not have written anything.
          final reached = frameLines.map((m) => int.parse(m.group(2)!)).reduce((a, b) => a > b ? a : b);
          final ran = script.split('\n').skip(1).take(reached).join('\n');
          final problem = executedScriptWriteProblem(ran);
          if (problem != null) throw StateError('The inline script can write or delete files, and the lines it ran before failing (1-$reached) $problem; only a read-only inspection can be explained.');
          ranThrough = reached;
        }
        // The inputs it was written to read, as for any inspection script.
        body = script;
        for (final m in RegExp(r'(?:>>?|mkdir\s+-p|rm\s+-\w+|touch|mv|cp)\s+(\S+)').allMatches(head)) {
          final path = m.group(1)!.replaceAll(RegExp('[\'"]'), '').replaceFirst(RegExp(r'[;&|]+$'), '');
          if (path == '/dev/null' || path.startsWith('2>&1') || path.startsWith('&')) continue;
          final rel = _projectRelative(root, path);
          if (rel != null && !path.startsWith('/private/tmp/') && !path.startsWith('/tmp/') && !path.startsWith(r'$')) {
            // Making a directory changes no file; anything else written inside the project does.
            if (m.group(0)!.startsWith('mkdir') && !path.contains(r'$') && !path.contains('..')) {
              directories.add(rel);
              continue;
            }
            throw StateError('The command writes inside the project ($path).');
          }
        }
      }
      // Input names the inspection read; a retained artifact must record consuming the same inputs.
      final tokens = <String>{
        for (final m in RegExp(r'[A-Za-z0-9][A-Za-z0-9_.-]{11,}').allMatches(body)) if (m.group(0)!.contains('_') && !RegExp(r'^[a-z_]+$').hasMatch(m.group(0)!)) m.group(0)!,
      };
      final supportEvents = [for (final id in (x['supporting_event_ids'] as List? ?? const [])) '$id'];
      final artifacts = [for (final a in (x['supporting_artifacts'] as List? ?? const []).whereType<Map>()) '${a['path']}'];
      if (supportEvents.isEmpty || artifacts.isEmpty) throw StateError('Name at least one later Bridge-verified passing check (supporting_event_ids) and one retained artifact that consumed the same inputs (supporting_artifacts).');
      // A strictly parsed read-only jq inspection cannot change anything, so it may also follow the Bridge's own verification of
      // the artifacts it read: a passing domain-integrity check (re-derived from those artifacts on every classification) then
      // supports it whatever its order. Any other inspection, and any other kind of check, must still come later.
      final readOnlyJq = hereDoc == null;
      for (final id in supportEvents) {
        final passed = checks.any((c) =>
            c['derived_from'] == null &&
            'ev_${c['seq']}' == id &&
            c['status'] == 'passed' &&
            ((c['seq'] as int) > event.seq || readOnlyJq && c['kind'] == 'domain_integrity'));
        if (!passed) throw StateError('$id is not a later check the Bridge verified as passed${readOnlyJq ? ' (nor an earlier Bridge-verified domain-integrity check of the artifacts it read)' : ''}.');
      }
      final bound = <Map<String, Object?>>[];
      for (final path in artifacts) {
        final rel = _projectRelative(root, path);
        if (rel == null) throw StateError('$path is outside the project.');
        final f = File(resolveInside(root, rel));
        final modified = f.lastModifiedSync();
        if (modified.isBefore(started) || modified.isAfter(finished)) throw StateError('$rel was not written inside this execution.');
        final bytes = f.readAsBytesSync();
        final text = utf8.decode(bytes, allowMalformed: true);
        final matched = tokens.where(text.contains).toList()..sort();
        if (matched.isEmpty) throw StateError('$rel does not record consuming any input the inspection read.');
        bound.add({'path': rel, 'sha256': sha256.convert(bytes).toString(), 'inputs_recorded': matched.take(5).toList()});
      }
      facts.addAll({
        'failed_event': eventId,
        'traceback_confined_to_inline_script': true,
        'read_only_inspection': true,
        'supporting_checks': supportEvents,
        'artifacts': bound,
        if (ranThrough != null) 'stopped_before_any_write': {'ran_through_line': ranThrough, 'writes_after_that_line_never_ran': true},
        if (directories.isNotEmpty) 'directories_created': directories,
      });
    } else if (kind == 'superseded_artifact_command') {
      facts.addAll(verifySupersededArtifactCommand(e: e, root: root, x: x, event: event, commands: executionCommands(e), ix: ix, relative: _projectRelative));
    } else if (kind == 'superseded_probe') {
      facts.addAll(verifySupersededProbe(e: e, root: root, x: x, event: event, checks: checks, ix: ix, commands: executionCommands(e), changed: changed));
    } else if (kind == 'baseline_report_unchanged') {
      // A failing JSON test report compared with an earlier retained JSON report by EXACT identity: every failing test
      // (suite path and name) and the sha256 of every error text. Counts and prose never qualify.
      final check = checks.where((c) => 'ev_${c['seq']}' == eventId && c['status'] == 'failed' && (c['artifact'] as Map?)?['path'] != null).firstOrNull;
      if (check == null) throw StateError('$eventId is not a failed check that wrote a readable JSON test report.');
      final currentRel = _projectRelative(root, '${(check['artifact'] as Map)['path']}');
      // One retained baseline report (`path`) or several (`paths`): the failures of a combined run may have been demonstrated
      // by separate baseline runs. Each report must itself be complete and written before this execution.
      final baselineSpec = x['baseline'] as Map?;
      final requested = [
        if (baselineSpec?['paths'] is List) ...[for (final p in baselineSpec!['paths'] as List) '$p'] else '${baselineSpec?['path'] ?? ''}',
      ];
      final baseRels = [for (final p in requested) _projectRelative(root, p)];
      if (currentRel == null || baseRels.isEmpty || baseRels.any((r) => r == null || r.isEmpty)) throw StateError('Both the current report and a baseline report inside the project are required.');
      if (baseRels.contains(currentRel)) throw StateError('The baseline report is the current report.');
      if (baseRels.toSet().length != baseRels.length) throw StateError('The same baseline report is listed twice.');
      final currentFile = File(resolveInside(root, currentRel));
      final baseFiles = [for (final r in baseRels) File(resolveInside(root, r!))];
      final baseRel = baseRels.first!;
      final baseFile = baseFiles.first;
      for (final f in baseFiles) {
        if (!f.lastModifiedSync().isBefore(started)) throw StateError('The baseline report ${f.path.split('/').last} was written at ${f.lastModifiedSync().toUtc().toIso8601String()}, not before this execution started (${started.toUtc().toIso8601String()}).');
      }
      final cur = reportIdentities(currentFile);
      final bases = [for (final f in baseFiles) reportIdentities(f)];
      if (cur.success != false || bases.any((b) => b.success != false)) throw StateError('Both reports must be complete runs that ended with failures (done success=false).');
      if (cur.failures.isEmpty || bases.any((b) => b.failures.isEmpty)) throw StateError('A report with no failing test identities cannot be compared.');
      // Exact comparison only: a failure matches a baseline run only when its complete error text is identical. Nothing is
      // normalized and variation between baseline runs is never read as proof that a difference is harmless.
      final baseTexts = <String, Set<String>>{}, baseFullTexts = <String, List<String>>{};
      for (final b in bases) {
        for (final entry in b.failures.entries) {
          (baseTexts[entry.key] ??= {}).add(entry.value);
          (baseFullTexts[entry.key] ??= []).add(b.texts[entry.key]!);
        }
      }
      final added = cur.failures.keys.where((k) => !baseTexts.containsKey(k)).toList()..sort();
      final changedText = <String>[
        for (final k in cur.failures.keys)
          if (baseTexts.containsKey(k) && !baseTexts[k]!.contains(cur.failures[k]) && !failureTextMatchesBaseline(cur.texts[k]!, baseFullTexts[k]!))
            '$k (${failureTextMismatchReason(cur.texts[k]!, baseFullTexts[k]!)})',
      ]..sort();
      if (added.isNotEmpty) throw StateError('${added.length} failing test(s) are not in the baseline report${bases.length > 1 ? 's' : ''}, for example: ${added.take(3).join('; ')}.');
      if (changedText.isNotEmpty) throw StateError('${changedText.length} failing test(s) fail with different error text than in the baseline report${bases.length > 1 ? 's' : ''}, for example: ${changedText.take(3).join('; ')}.');
      final fixed = baseTexts.keys.where((k) => !cur.failures.containsKey(k)).length;
      final named = <String>{
        for (final k in cur.failures.keys) ?_projectRelative(root, k.substring(0, k.indexOf(': '))),
      };
      final touched = named.where(changed.contains).toList()..sort();
      if (touched.isNotEmpty) throw StateError('This execution changed test files that contain failing tests: ${touched.take(5).join(', ')}.');
      facts.addAll({
        'current_report': currentRel,
        'current_report_sha256': sha256.convert(currentFile.readAsBytesSync()).toString(),
        'baseline_report': baseRel,
        'baseline_report_sha256': sha256.convert(baseFile.readAsBytesSync()).toString(),
        'baseline_written_at': baseFile.lastModifiedSync().toUtc().toIso8601String(),
        'failing_identities': cur.failures.length,
        'baseline_reports': [
          for (var i = 0; i < baseFiles.length; i++)
            {
              'path': baseRels[i],
              'sha256': sha256.convert(baseFiles[i].readAsBytesSync()).toString(),
              'written_at': baseFiles[i].lastModifiedSync().toUtc().toIso8601String(),
              'failing_identities': bases[i].failures.length,
            },
        ],
        'baseline_failing_identities': baseTexts.length,
        'new_failures': 0,
        'error_texts_identical': true,
        'no_longer_failing': fixed,
        'failing_test_files_changed_by_execution': 0,
        'baseline_basis': baseRel,
      });
    } else if (kind == 'baseline_findings_unchanged') {
      // A plain (unpiped) project guard that exited non-zero, whose complete findings equal an earlier retained findings
      // file line for line, over files this execution did not change.
      // The guard's complete output and status: the event's own, or a retained step's file and exit status as the Bridge
      // verified them (`guard > OUT 2>&1; echo $? > OUT.exit`), which is the guard's own status just the same.
      final retained = step == null ? null : checks.where((c) => 'ev_${c['seq']}' == eventId && c['step'] == step && c['derived_from'] != null).firstOrNull;
      if (step != null && retained == null) throw StateError('$eventId step $step is not a retained validator step of ${e.id}.');
      final command = retained != null ? '${retained['command']}' : executionCommands(e)[event.toolUseId] ?? '';
      if (!RegExp(r'^dart run tool/[A-Za-z0-9_]+\.dart$').hasMatch(_withoutRootCd(command.trim(), root))) throw StateError('The target must be one plain project guard command (no pipe or redirect) so its exit status is the guard\'s own.');
      final finding = RegExp(r'((?:lib|test|tool)/[^\s:]+\.dart:\d+ \S+ [^\n]+)');
      final String output;
      final int exitCode;
      final retainedFacts = <String, Object?>{};
      if (retained != null) {
        if (retained['status'] != 'failed') throw StateError('The target is ${retained['status']}, not a failed check.');
        final r = _checkRetained(e, root, retained);
        if (r.exit == 0) throw StateError('$eventId step $step did not exit non-zero.');
        output = r.text;
        exitCode = r.exit;
        retainedFacts.addAll({'step': step, 'retained_file': retained['retained_file'], 'retained_sha256': r.sha256, if (retained['retained_exit_file'] != null) 'retained_exit_file': retained['retained_exit_file']});
      } else {
        if (event.status != 'error' || event.exitCode == null || event.exitCode == 0) throw StateError('$eventId did not exit non-zero.');
        output = '${ix.fullOutput(event, 0, event.outputChars ?? 0)?['text'] ?? event.output ?? ''}';
        exitCode = event.exitCode!;
      }
      // A guard may report one construct more than once; every reported line counts, so findings compare as multisets.
      final currentFindings = [for (final m in finding.allMatches(output)) m.group(1)!.trim()]..sort();
      final trailer = RegExp(r'([A-Z_]+ FAIL: (\d+) unreviewed constructs)').firstMatch(output);
      final baseRel = '${(x['baseline'] as Map?)?['path'] ?? ''}'.trim();
      if (baseRel.isEmpty) throw StateError('A baseline findings file is required: inside the project, or a retained file of an earlier execution of ${e.projectId}.');
      final baseFile = File(evidencePath(e, root, baseRel));
      if (!baseFile.lastModifiedSync().isBefore(started)) throw StateError('The baseline findings were written at ${baseFile.lastModifiedSync().toUtc().toIso8601String()}, not before this execution started.');
      // A retained `<label>.out` of an earlier execution is complete only with its own `<label>.exit` beside it, written before
      // this execution started and holding the guard's non-zero status (2026-11-25).
      final inStore = !baseFile.path.startsWith(root.endsWith('/') ? root : '$root/');
      final baseExitPath = baseFile.path.endsWith('.out') ? '${baseFile.path.substring(0, baseFile.path.length - 4)}.exit' : null;
      int? baseExit;
      if (baseExitPath != null && File(baseExitPath).existsSync()) {
        if (FileSystemEntity.isLinkSync(baseExitPath)) throw StateError('The baseline exit-status file is a link.');
        if (!File(baseExitPath).lastModifiedSync().isBefore(started)) throw StateError('The baseline exit-status file was written after this execution started.');
        baseExit = int.tryParse(File(baseExitPath).readAsStringSync().trim());
        if (baseExit == null) throw StateError('The baseline exit-status file does not hold a single integer.');
        if (baseExit == 0) throw StateError('The baseline guard run exited 0, so it does not show the findings already failed.');
      } else if (inStore) {
        throw StateError('The baseline $baseRel has no exit-status file beside it, so it is not a complete guard run (output plus exit status).');
      }
      final baseText = baseFile.readAsStringSync();
      final baseFindings = [for (final m in finding.allMatches(baseText)) m.group(1)!.trim()]..sort();
      final baseTrailer = RegExp(r'([A-Z_]+ FAIL: (\d+) unreviewed constructs)').firstMatch(baseText);
      if (currentFindings.isEmpty || baseFindings.isEmpty) throw StateError('No findings could be read from the guard output or the baseline file.');
      if (trailer != null && int.parse(trailer.group(2)!) != currentFindings.length) throw StateError('The guard reports ${trailer.group(2)} constructs but ${currentFindings.length} findings were read.');
      if (baseTrailer != null && baseTrailer.group(1) != trailer?.group(1)) throw StateError('The baseline summary line differs from the guard\'s.');
      final added = _without(currentFindings, baseFindings), gone = _without(baseFindings, currentFindings);
      if (added.isNotEmpty || gone.isNotEmpty) throw StateError('The findings differ from the baseline: ${added.length} new, ${gone.length} absent.');
      final named = <String>{for (final f in currentFindings) f.substring(0, f.indexOf(':'))};
      final touched = named.where(changed.contains).toList()..sort();
      if (touched.isNotEmpty) throw StateError('This execution changed files the guard names: ${touched.take(5).join(', ')}.');
      facts.addAll({
        'command': command.trim(),
        'exit_code': exitCode,
        'findings': currentFindings.length,
        'baseline_path': baseRel,
        'baseline_exit_code': ?baseExit,
        'baseline_sha256': sha256.convert(utf8.encode(baseText)).toString(),
        'baseline_written_at': baseFile.lastModifiedSync().toUtc().toIso8601String(),
        'named_files_changed_by_execution': 0,
        ...retainedFacts,
      });
    } else if (kind == 'removed_exploratory_probe') {
      // An unverifiable (piped, summary-filtered) run of a temporary probe test that was removed from the project before
      // the execution ended. It was never a required acceptance check; it is not counted as passed.
      final check = checks.where((c) => 'ev_${c['seq']}' == eventId && c['status'] == 'unknown' && c['derived_from'] == null).firstOrNull;
      if (check == null) throw StateError('$eventId is not an unverifiable (unknown) check.');
      final paths = {for (final m in RegExp(r'(?:^|\s)((?:test|integration_test)/[A-Za-z0-9_./-]+_test\.dart)').allMatches('${check['command']}')) m.group(1)!};
      if (paths.length != 1) throw StateError('The check must name exactly one test file (it names ${paths.length}).');
      final rel = paths.single;
      if (File(resolveInside(root, rel)).existsSync()) throw StateError('$rel still exists in the project; only a removed temporary probe qualifies.');
      final supportEvents = [for (final id in (x['supporting_event_ids'] as List? ?? const [])) '$id'];
      if (supportEvents.isEmpty) throw StateError('Name the later Bridge-verified passing checks that cover the real acceptance tests (supporting_event_ids).');
      for (final id in supportEvents) {
        if (!checks.any((c) => c['derived_from'] == null && 'ev_${c['seq']}' == id && c['status'] == 'passed')) throw StateError('$id is not a check the Bridge verified as passed.');
      }
      facts.addAll({'probe_path': rel, 'probe_present_in_final_tree': false, 'supporting_checks': supportEvents, 'counted_as_passed': false});
    } else if (kind == 'post_check_stream_interruption') {
      if (event.kind != 'final' || event.status != 'error') {
        throw StateError('$eventId is not a terminal agent turn error event.');
      }
      if (e.exitCode != 0) {
        throw StateError('The process exited ${e.exitCode} (non-zero); only a post-check stream interruption with exit_code 0 qualifies.');
      }
      final supportEvents = [for (final id in (x['supporting_event_ids'] as List? ?? const [])) '$id'];
      if (supportEvents.isEmpty) {
        throw StateError('Name at least one Bridge-verified passing check (supporting_event_ids) that completed before the terminal stream error.');
      }
      for (final id in supportEvents) {
        final passed = checks.any((c) => 'ev_${c['seq']}' == id && c['status'] == 'passed' && ((c['seq'] as int?) ?? 0) < event.seq);
        if (!passed) {
          throw StateError('$id is not an earlier check the Bridge verified as passed.');
        }
      }
      if (checks.any((c) => c['status'] == 'failed' || c['status'] == 'command_error' || c['status'] == 'unknown')) {
        throw StateError('Failed or unknown checks exist in this execution; a stream interruption explanation requires clean verified checks.');
      }
      facts.addAll({
        'terminal_event': eventId,
        'exit_code': e.exitCode,
        'supporting_checks': supportEvents,
        'execution_state_preserved': e.state.name,
      });
    } else if (kind == 'owner_marked_covered') {
      final failed = openFailedCheck(checks, eventId, step);
      if (failed == null) throw StateError('$eventId${step == null ? '' : '/$step'} is not an open failed check of ${e.id}.');
      final by = '${(x['covered_by'] as Map?)?['event_id'] ?? ''}';
      final byStep = (x['covered_by'] as Map?)?['step'] as String?;
      final covering = laterPassingChecksOfSameKind(checks, failed).where((c) => 'ev_${c['seq']}' == by && c['step'] == byStep).firstOrNull;
      if (covering == null) {
        throw StateError('$by${byStep == null ? '' : '/$byStep'} is not a later passing check of the same kind in ${e.id}, so it cannot cover $eventId.');
      }
      final m = x['marked_by'];
      if (m is! Map || m['authenticated'] != true || m['channel'] != 'monitor') throw StateError('Only the owner, in the Monitor, marks a check as covered.');
      String clip(Object? v) => '$v'.length > 300 ? '${'$v'.substring(0, 300)}…' : '$v';
      facts.addAll({
        'failed': {'event_id': eventId, 'step': ?step, 'kind': failed['kind'], 'status': failed['status'], 'basis': clip(failed['basis']), 'command': clip(failed['command'])},
        'covered_by': {'event_id': by, 'step': ?byStep, 'kind': covering['kind'], 'status': 'passed', 'basis': clip(covering['basis']), 'command': clip(covering['command'])},
        'bridge_matched_scope': false,
      });
    } else {
      throw StateError('Unsupported explanation kind. Supported: ${explanationKinds.join(', ')}.');
    }
  } on StateError catch (error) {
    problems.add(error.message);
  } on FileSystemException catch (error) {
    problems.add('A named artifact is missing or unreadable (${error.message}).');
  } on ArgumentError catch (error) {
    problems.add('A named path is not allowed: ${error.message}');
  }
  return {'valid': problems.isEmpty, 'problems': problems, 'facts': facts};
}

/// Whether an inline script [body] can write, move or delete files (so it is not a read-only inspection).
bool inlineScriptCanWrite(String body) => RegExp(
  r'''open\([^)]*,\s*['"][^'"]*[wax+]|\.write\w*\(|os\.(remove|unlink|rename|replace|makedirs|mkdir|rmdir|system)|subprocess|shutil\.|rmtree|\.unlink\(|writeAs(String|Bytes)|File\([^)]*\)\.(create|delete)''',
).hasMatch(body);

/// [a] without one occurrence of each element of [b] (multiset difference).
List<String> _without(List<String> a, List<String> b) {
  final rest = [...a];
  for (final x in b) {
    rest.remove(x);
  }
  return rest;
}

/// Standard-library modules whose import runs no project code and writes nothing.
const _inspectionModules = {
  'json', 're', 'hashlib', 'collections', 'itertools', 'functools', 'math', 'statistics', 'sys', 'os', 'pathlib', 'glob',
  'csv', 'datetime', 'textwrap', 'string', 'unicodedata', 'difflib', 'typing', 'dataclasses', 'operator', 'fnmatch',
  'pprint', 'decimal', 'fractions', 'heapq', 'bisect', 'copy', 'enum', 'base64', 'binascii', 'struct',
};

/// Why the Python lines [ran] (the part of an inline script that executed) could have written a file, or null: a write,
/// move or delete, an `open` whose mode is not a literal read mode, dynamic code (`exec`, `eval`, `__import__`), a path
/// method that changes the file system, or an import outside [_inspectionModules].
String? executedScriptWriteProblem(String ran) {
  if (inlineScriptCanWrite(ran)) return 'contain a write, move or delete';
  for (final m in RegExp(r'\bopen\(([^()]*(?:\([^()]*\)[^()]*)*)\)').allMatches(ran)) {
    final args = m.group(1)!;
    final mode = RegExp(r'''^[^,]*,\s*(?:mode\s*=\s*)?['"]([a-z]*)['"]''').firstMatch(args);
    if (args.contains(',') && (mode == null || !RegExp(r'^r[bt]?$').hasMatch(mode.group(1)!))) return 'open a file in a mode that is not a literal read mode';
  }
  if (RegExp(r'\b(?:exec|eval|compile|__import__|getattr|setattr)\s*\(|importlib').hasMatch(ran)) return 'run dynamic code';
  if (RegExp(r'\.(?:touch|mkdir|rename|replace|symlink_to|hardlink_to|chmod|write_text|write_bytes|open)\s*\(').hasMatch(ran) &&
      RegExp(r'\bpathlib\b|\bPath\b').hasMatch(ran)) {
    return 'use a path method that can change files';
  }
  if (RegExp(r'\bos\.(?:popen|exec\w*|spawn\w*|chmod|chown|link|symlink|truncate)\b').hasMatch(ran)) {
    return 'call an operating-system function that can change files';
  }
  for (final m in RegExp(r'^\s*(?:from\s+([\w.]+)\s+import\b|import\s+([\w.,\s]+?)(?:\s+as\s+\w+)?\s*$)', multiLine: true).allMatches(ran)) {
    final modules = m.group(1) != null ? [m.group(1)!] : m.group(2)!.split(',').map((x) => x.trim().split(RegExp(r'\s+')).first);
    for (final module in modules) {
      if (!_inspectionModules.contains(module.split('.').first)) return 'import $module, which is not a read-only standard-library module';
    }
  }
  return null;
}

/// Re-verifies every recorded explanation now; each carries `valid`, `problems` and the facts it stands on.
List<Map<String, Object?>> currentExplanations(Execution e, String root, List<Map<String, Object?>> checks, ReviewEventIndex ix) {
  final recorded = readExplanations(e);
  if (recorded.isEmpty) return const [];
  return [
    for (final x in recorded)
      () {
        final v = verifyExplanation(e, root, x, checks, ix);
        final recordedFacts = x['facts'] as Map? ?? const {};
        final liveFacts = v['facts'] as Map;
        final same = v['valid'] != true || jsonEncode(_stable(recordedFacts)) == jsonEncode(_stable(liveFacts));
        return {
          ...x,
          'valid': v['valid'] == true && same,
          'problems': [...(v['problems'] as List), if (!same) 'The retained evidence changed since this explanation was recorded.'],
        };
      }(),
  ];
}

Object? _stable(Object? v) => v is Map ? {for (final k in (v.keys.map((k) => '$k').toList()..sort())) k: _stable(v[k])} : v is List ? [for (final i in v) _stable(i)] : v;

/// Marks checks covered by a valid explanation with a `resolution`, and returns the list. A check keeps its status; only its
/// resolution changes, exactly as a later corrective run would.
void applyCheckExplanations(List<Map<String, Object?>> checks, List<Map<String, Object?>> explanations) {
  for (final x in explanations) {
    // Guard findings explain the guard's check (the event's own, or its retained step); the failed command event itself is
    // explained through explanationOfEvent.
    final findings = x['kind'] == 'baseline_findings_unchanged';
    if (x['valid'] != true || !(findings || const ['baseline_unchanged', 'superseded_probe', 'baseline_report_unchanged', 'removed_exploratory_probe', 'owner_marked_covered'].contains(x['kind']))) continue;
    final target = x['target'] as Map;
    for (var i = 0; i < checks.length; i++) {
      final c = checks[i];
      if ('ev_${c['seq']}' != target['event_id'] || c['step'] != target['step'] || c['resolution'] != null) continue;
      if (x['kind'] == 'owner_marked_covered') {
        final by = (x['facts'] as Map)['covered_by'] as Map;
        final m = x['marked_by'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': by['event_id'],
            'step': ?by['step'],
            'classification': 'corrected_and_verified',
            'basis': 'Marked by the owner (${m['who'] ?? 'owner'}, ${x['recorded_at']}) as covered by the later passing check ${by['event_id']}${by['step'] == null ? '' : '/${by['step']}'} of this run (${by['command']}). '
                'The Bridge confirmed that check passed later in the same run and is of the same kind; the scope match is the owner\'s judgment, not the Bridge\'s. The raw result is unchanged.',
            'family': c['failure_family'] ?? c['kind'],
            'supersedes': 'ev_${c['seq']}',
            'explanation_id': x['id'],
            'explanation_kind': 'owner_marked_covered',
            'marked_by_owner': true,
          },
        };
        continue;
      }
      if (x['kind'] == 'removed_exploratory_probe') {
        final f = x['facts'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': x['id'],
            'classification': 'explained_diagnostic',
            'basis': 'Audited explanation ${x['id']}: an unverifiable run of the temporary probe ${f['probe_path']}, removed from the project before the execution ended. It is not counted as passed and is not an acceptance check.',
            'family': c['kind'],
            'explanation_id': x['id'],
            'explanation_kind': 'removed_exploratory_probe',
          },
        };
        continue;
      }
      if (findings) {
        final f = x['facts'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': x['id'],
            'classification': 'known_baseline',
            'basis': 'Audited explanation ${x['id']}: the guard exited ${f['exit_code']} with ${f['findings']} findings, line for line the findings of the earlier retained baseline ${f['baseline_path']} (written ${f['baseline_written_at']}), and this execution changed none of the files they name. The check stays failed; only its inherited status is recorded.',
            'family': c['kind'],
            'explanation_id': x['id'],
            'explanation_kind': 'baseline_findings_unchanged',
          },
        };
        continue;
      }
      if (x['kind'] == 'baseline_report_unchanged') {
        final f = x['facts'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': x['id'],
            'classification': 'known_baseline',
            'basis': 'Audited explanation ${x['id']}: all ${f['failing_identities']} failing tests (suite path and name) and every error text equal (${(f['volatile_bindings'] as List? ?? const []).isEmpty ? 'exactly' : '${(f['volatile_bindings'] as List).length} with recorded volatile-field bindings proven by the baseline runs themselves'}) the earlier retained report ${f['baseline_report']} (sha256 ${f['baseline_report_sha256']}, written ${f['baseline_written_at']}); 0 new failures. The check stays failed; only its inherited status is recorded.',
            'family': c['kind'],
            'explanation_id': x['id'],
            'explanation_kind': 'baseline_report_unchanged',
          },
        };
        continue;
      }
      if (x['kind'] == 'superseded_probe') {
        final f = x['facts'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': (x['supporting_event_ids'] as List).first,
            'classification': 'corrected_and_verified',
            'basis': 'Audited explanation ${x['id']}: ${c['status'] == 'unknown' ? 'an unverifiable' : 'a failing'} run of the deliberate pre-fix probe ${f['probe_path']} (removed from the project). Its ${(f['probe_cases'] as List).length} cases are paired with regression tests that a later verified run passed (${(f['covering_runs'] as Map).values.toSet().join(', ')}). The raw result is unchanged; the pairing itself is the caller\'s assertion.',
            'family': c['kind'],
            'supersedes': 'ev_${c['seq']}',
            'explanation_id': x['id'],
            'explanation_kind': 'superseded_probe',
          },
        };
        continue;
      }
      checks[i] = {
        ...c,
        'resolution': {
          'event_id': x['id'],
          'classification': 'known_baseline',
          'basis': 'Audited explanation ${x['id']}: the identical failure output existed before this execution (${(x['facts'] as Map)['baseline_path']}, written ${(x['facts'] as Map)['baseline_written_at']}) and this execution changed none of the files it names.',
          'family': c['kind'],
          'explanation_id': x['id'],
        },
      };
    }
  }
}

/// The valid explanation, if any, of the failed command event [eventId] (exploratory kind).
Map<String, Object?>? explanationOfEvent(List<Map<String, Object?>> explanations, String eventId) =>
    explanations.where((x) => x['valid'] == true && (x['kind'] == 'exploratory_superseded' || x['kind'] == 'superseded_artifact_command' || x['kind'] == 'baseline_findings_unchanged' || x['kind'] == 'post_check_stream_interruption') && (x['target'] as Map)['event_id'] == eventId).firstOrNull;

String _commandKey(Map<String, Object?> c) => '${c['kind']}|${'${c['command']}'.replaceAll(RegExp(r'\s+'), ' ').trim()}';

/// Resolves an invocation whose own output was lost to a later overwrite, narrowly.
///
/// The earlier invocation stays `unknown` in the raw history; its lost output is never presented as recovered. It stops
/// blocking only when a LATER invocation of the identical command (same kind and text) wrote the very same retained file and
/// the Bridge verified that later outcome: the later one failed and an audited, currently valid `baseline_unchanged`
/// explanation covers it (an identical failure signature that pre-dates the execution, with the named files unchanged).
/// A later failure without that explanation, or one that differs in command, file or signature, resolves nothing: the
/// earlier invocation stays a blocker.
void supersedeUnavailableOutputs(List<Map<String, Object?>> checks) {
  for (var i = 0; i < checks.length; i++) {
    final c = checks[i];
    if (c['derived_from'] == null || c['status'] != 'unknown' || c['resolution'] != null || c['output_unavailable'] != true) continue;
    for (final p in checks) {
      final r = p['resolution'];
      if (p['derived_from'] == null || (p['seq'] as int) <= (c['seq'] as int) || p['status'] != 'failed' || r is! Map) continue;
      if (r['classification'] != 'known_baseline' || r['explanation_id'] == null) continue;
      if (_commandKey(p) != _commandKey(c) || p['retained_file'] != c['retained_file']) continue;
      checks[i] = {
        ...c,
        'resolution': {
          'event_id': p['derived_from'],
          'step': p['step'],
          'classification': 'known_baseline',
          'basis': 'This invocation\'s own output was overwritten by the later identical invocation ${p['derived_from']}/${p['step']} of the same command on the same file, so it was never recovered and stays unknown in the raw history. The later invocation\'s complete output was read by the Bridge and independently verified as an unchanged baseline failure by audited explanation ${r['explanation_id']}; the current requirement is satisfied by that verified later evidence, not by the lost output.',
          'family': c['kind'],
          'explanation_id': r['explanation_id'],
          'supersedes': c['derived_from'],
          'output_unavailable': true,
          'superseded_by': {'event_id': p['derived_from'], 'step': p['step'], 'retained_sha256': p['retained_sha256']},
        },
      };
      break;
    }
  }
}

/// Commands a read-only inspection may use. Anything else (an interpreter, a compiler, `sed -i`, `rm`, `mv`) is a different
/// kind of command and is never explained as an inspection.
const _readOnly = {'jq', 'sort', 'uniq', 'wc', 'comm', 'echo', 'head', 'tail', 'cut', 'grep', 'cat', 'ls', 'diff', 'tr', 'printf'};

/// Refuses unless [command] is a read-only shell inspection whose only failure is its own jq filter or argument handling.
///
/// The command may assign plain variables (`NAME=value;` or `NAME=value &&`), run [_readOnly] tools, loop over a literal word
/// list (`for NAME in "a b"; do … done`, `set -- $NAME`, positional `$1`), and write only to `/private/tmp` or `/tmp` (so a
/// variable naming a temporary directory is resolved first). Its last command must be a `jq` pipeline (`jq … | cut …` is
/// still a jq command: only the filter can fail the inspection). The failure must be jq's own (exit 2 usage, 3 compile, 5
/// runtime, with a `jq:` diagnostic) or the shell refusing an unquoted `=`-word (`echo ====` under zsh, exit 1, printing
/// `(eval):N: === not found`); nothing else may have failed. Command substitution, background jobs and any tool outside the
/// read-only set are refused, so what ran could not have changed anything.
void requireReadOnlyJqInspection(String command, String output, int? exit) {
  final problem = 'Only a failed inline script or a read-only jq inspection can be explained';
  final vars = <String, String>{};
  var rest = command.trim();
  final assign = RegExp(r'^([A-Za-z_]\w*)=([^\s;&|<>$`()"\x27]+)\s*(?:;|&&)\s*');
  for (var m = assign.firstMatch(rest); m != null; m = assign.firstMatch(rest)) {
    vars[m.group(1)!] = m.group(2)!;
    rest = rest.substring(m.end);
  }
  // Loop variables and positional parameters only ever hold the loop's literal words (or nothing); a placeholder keeps them
  // from being mistaken for a path, so a redirect to one is still refused.
  const placeholder = '\u0001loop';
  for (final m in RegExp(r'(?:^|[;&|\s])for\s+([A-Za-z_]\w*)\s+in\s').allMatches(rest)) {
    vars.putIfAbsent(m.group(1)!, () => placeholder);
  }
  final statements = <List<String>>[];
  final startsItem = <bool>[]; // whether each statement begins a list item (after `;`, `&&`, newline) rather than a pipeline stage
  var nextStartsItem = true;
  var words = <String>[], word = StringBuffer(), quote = '', inWord = false;
  void endWord() {
    if (inWord) words.add(word.toString());
    word = StringBuffer();
    inWord = false;
  }

  void endStatement({bool listEnd = true}) {
    endWord();
    if (words.isNotEmpty) {
      statements.add(words);
      startsItem.add(nextStartsItem);
    }
    words = <String>[];
    nextStartsItem = listEnd;
  }

  for (var i = 0; i < rest.length; i++) {
    final c = rest[i];
    if (quote == "'") {
      if (c == "'") {
        quote = '';
      } else {
        word.write(c);
      }
      continue;
    }
    if (c == '`' || (c == r'$' && i + 1 < rest.length && rest[i + 1] == '(')) throw StateError('$problem; a command substitution can run anything.');
    if (c == r'$') {
      final tail = rest.substring(i + 1);
      final name = RegExp(r'^(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*)|(\d))').firstMatch(tail);
      final key = name == null ? null : name.group(1) ?? name.group(2);
      final value = name == null ? null : name.group(3) != null ? placeholder : vars[key];
      if (value == null) throw StateError('$problem; it expands a variable the command did not assign.');
      word.write(value);
      inWord = true;
      i += name!.group(0)!.length;
      continue;
    }
    if (quote == '"') {
      if (c == '"') {
        quote = '';
      } else {
        word.write(c);
      }
      continue;
    }
    if (c == "'" || c == '"') {
      quote = c;
      inWord = true;
    } else if (c == '|') {
      if (i + 1 < rest.length && rest[i + 1] == '|') {
        i++;
        endStatement();
      } else {
        endStatement(listEnd: false); // a pipeline stage: the list item continues
      }
    } else if (c == ';' || c == '\n') {
      endStatement();
    } else if (c == '&') {
      if (i + 1 < rest.length && rest[i + 1] == '&') {
        i++;
        endStatement();
      } else if (word.isNotEmpty && word.toString().endsWith('>')) {
        word.write(c);
      } else {
        throw StateError('$problem; it starts a background job.');
      }
    } else if (c == ' ' || c == '\t') {
      endWord();
    } else {
      word.write(c);
      inWord = true;
    }
  }
  if (quote.isNotEmpty) throw StateError('$problem; its quoting is unbalanced.');
  endStatement();
  // Loop structure is not a command: `for NAME in WORDS`, `do`, `done`.
  final commands = <List<String>>[];
  var lastItem = -1;
  for (var i = 0; i < statements.length; i++) {
    var st = statements[i];
    if (st.first == 'do') st = st.sublist(1);
    if (st.isEmpty || st.first == 'done') continue;
    if (st.first == 'for') {
      if (!(st.length >= 3 && st[2] == 'in')) throw StateError('$problem; its loop is not "for NAME in WORDS".');
      continue;
    }
    if (st.first == 'set' && !(st.length >= 2 && st[1] == '--')) throw StateError('$problem; "set" may only assign positional parameters (set --).');
    commands.add(st);
    if (startsItem[i]) lastItem = commands.length - 1;
  }
  if (commands.isEmpty || lastItem < 0 || commands[lastItem].first != 'jq') throw StateError('$problem; this command does not end in a jq filter.');
  for (final st in commands) {
    if (st.first != 'set' && !_readOnly.contains(st.first)) throw StateError('$problem; "${st.first}" is not a read-only inspection tool.');
    for (var i = 0; i < st.length; i++) {
      final w = st[i];
      final m = RegExp(r'^(\d?)(>>?|<)(&\d)?(.*)$').firstMatch(w);
      if (m == null || w.startsWith('-')) continue;
      if (m.group(3) != null || m.group(2) == '<') continue;
      final path = m.group(4)!.isNotEmpty ? m.group(4)! : i + 1 < st.length ? st[i + 1] : '';
      if (path == '/dev/null') continue;
      if (!(path.startsWith('/private/tmp/') || path.startsWith('/tmp/')) || path.contains('..')) throw StateError('$problem; it writes outside a temporary directory ($path).');
    }
  }
  final lines = const LineSplitter().convert(output);
  final shellEquals = exit == 1 && lines.any((l) => RegExp(r'^\(eval\):\d+: =\S* not found$').hasMatch(l));
  if (!shellEquals) {
    if (exit == null || !const [2, 3, 5].contains(exit)) {
      throw StateError('$problem; its exit status ($exit) is not one of jq\'s own error codes (2, 3 or 5), and it is not the shell refusing an unquoted "=" word.');
    }
    if (!lines.any((l) => l.startsWith('jq: '))) throw StateError('$problem; the output shows no jq filter error.');
  }
  if (lines.any((l) => RegExp(r'^(?:sort|comm|wc|cat|head|tail|cut|grep|diff|uniq|tr|ls|echo|printf): |No such file or directory|command not found|Permission denied').hasMatch(l))) {
    throw StateError('$problem; another tool also failed, so the failure is not confined to the jq filter.');
  }
}

/// The same guard's retained output in the earlier execution [x], or null. The guard is identified by its command, never by
/// the file's label (2026-11-25: one run saved it as `qarch.out`, the next as `arch.out`): first a `<label>.out` whose wrapper
/// line (`$ <command>`) names exactly [command], then the file at the same place ([relative]) unless its own wrapper line
/// names another command. Only a plain file with its own `<label>.exit` beside it counts; links are never followed.
File? _earlierGuardOutput(Execution x, String relative, String command) {
  String? firstLine(File f) {
    try {
      final raf = f.openSync();
      try {
        final bytes = raf.readSync(4096);
        return utf8.decode(bytes, allowMalformed: true).split('\n').first;
      } finally {
        raf.closeSync();
      }
    } on FileSystemException {
      return null;
    }
  }

  bool complete(File f) =>
      f.path.endsWith('.out') && !FileSystemEntity.isLinkSync(f.path) && File('${f.path.substring(0, f.path.length - 4)}.exit').existsSync();
  final folder = Directory('${x.dir}/${relative.contains('/') ? relative.substring(0, relative.lastIndexOf('/')) : ''}');
  if (folder.existsSync()) {
    final named = [
      for (final f in folder.listSync(followLinks: false).whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path)))
        if (complete(f) && firstLine(f)?.trim() == '\$ $command') f,
    ];
    if (named.isNotEmpty) return named.first;
  }
  final same = File('${x.dir}/$relative');
  if (!same.existsSync() || !complete(same)) return null;
  final line = firstLine(same) ?? '';
  return line.startsWith(r'$ ') && line.substring(2).trim() != command ? null : same;
}

/// B (2026-11-25): a project guard that fails with exactly the findings it had in the most recent earlier ACCEPTED execution of
/// the same project, over files this execution did not change, is an unchanged baseline, recognized automatically.
///
/// For each failed retained step of a plain guard command (`dart run tool/<name>.dart`) with no resolution yet, the Bridge
/// takes the most recent earlier execution of the project that finished before this one started, was accepted by its
/// independent review, and retained the same step's output at the same place in its own folder (`<label>.out` beside its
/// `<label>.exit`, written by the same command). It then verifies exactly what an audited `baseline_findings_unchanged`
/// explanation verifies ([verifyExplanation]): the findings compare equal as a multiset, the baseline run is complete and
/// failed, it was written before this execution started, and this execution changed none of the files the findings name.
/// Only then is the check resolved `known_baseline`, naming the baseline execution, its file and the time. A new finding, a
/// missing finding, or a changed named file leaves it active. Raw results are never changed.
void applyAutomaticGuardBaselines(
  Execution e,
  String root,
  List<Map<String, Object?>> checks,
  ReviewEventIndex ix,
  Iterable<Execution> projectExecutions,
) {
  final started = e.startedAt;
  if (started == null) return;
  bool accepted(Execution x) {
    try {
      final review = (jsonDecode(File('${x.dir}/completion.json').readAsStringSync()) as Map)['review'] as Map?;
      return review?['status'] == 'reviewed' && review?['acceptance_met'] == true;
    } on Object {
      return false;
    }
  }

  final earlier = [
    for (final x in projectExecutions)
      if (x.id != e.id && x.projectId == e.projectId && x.finishedAt != null && x.finishedAt!.isBefore(started) && accepted(x)) x,
  ]..sort((a, b) => b.finishedAt!.compareTo(a.finishedAt!));
  for (var i = 0; i < checks.length; i++) {
    final c = checks[i];
    if (c['derived_from'] == null || c['status'] != 'failed' || c['resolution'] != null || c['step'] == null) continue;
    final command = '${c['recorded_command'] ?? c['command']}'.trim();
    if (!RegExp(r'^dart run tool/[A-Za-z0-9_]+\.dart$').hasMatch(command)) continue;
    final own = '${c['retained_file']}';
    final prefix = '${e.dir}/';
    if (!own.startsWith(prefix)) continue;
    final relative = own.substring(prefix.length);
    for (final x in earlier) {
      final candidate = _earlierGuardOutput(x, relative, command);
      if (candidate == null) continue;
      final draft = {
        'kind': 'baseline_findings_unchanged',
        'target': {'event_id': 'ev_${c['seq']}', 'step': c['step']},
        'baseline': {'path': candidate.path},
      };
      final verdict = verifyExplanation(e, root, draft, checks, ix);
      if (verdict['valid'] == true) {
        final f = verdict['facts'] as Map;
        checks[i] = {
          ...c,
          'resolution': {
            'event_id': x.id,
            'classification': 'known_baseline',
            'basis': 'Unchanged baseline from ${x.id} (recognized automatically): the guard exited ${f['exit_code']} with ${f['findings']} findings, '
                'line for line the findings of ${x.id}\'s retained ${candidate.path} (written ${f['baseline_written_at']}, exit ${f['baseline_exit_code'] ?? 'non-zero'}), '
                'an earlier execution accepted by its review, and this execution changed none of the files they name. The check stays failed.',
            'family': c['kind'],
            'automatic': true,
            'baseline_execution': x.id,
            'baseline_path': candidate.path,
            'baseline_sha256': f['baseline_sha256'],
            // Deterministic, so a reconciliation preview of the same evidence is identical: the moment this run's evidence
            // was final. When it cleared a request is recorded in that request's history.
            'recognized_at': e.finishedAt?.toUtc().toIso8601String(),
            'explanation_kind': 'baseline_findings_unchanged',
          },
        };
      }
      // Only the most recent accepted execution that ran this guard is the baseline; an older one is never preferred.
      break;
    }
  }
}
