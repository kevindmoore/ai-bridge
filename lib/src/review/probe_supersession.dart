import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../execution/execution.dart';
import '../monitor/monitor_metrics.dart' show checkCoversTestFile;
import '../monitor/monitor_outcomes.dart' show normalizeTestPath;
import '../security/paths.dart';
import 'review_events.dart';

/// Evidence for an explanation of kind `superseded_probe`: a deliberate pre-fix probe test, run red to demonstrate a defect,
/// then removed from the project once the defect was fixed and covered by regression tests that a later run passed.
///
/// The raw failing runs stay in the history. The Bridge verifies, and re-verifies every time the explanation is applied:
///
/// * the target run executed exactly the probe file and every failure it shows belongs to that file's own cases;
/// * the probe file is gone from the project and is not part of the execution's change set;
/// * the retained probe source is the very source the execution wrote, and the retained pre-fix log shows every case red;
/// * the caller's case-to-regression pairing is exact (every probe case once, nothing extra), each regression test exists in a
///   file this execution wrote, and none was edited after the covering run;
/// * a later Bridge-verified passing run covers each regression file, its retained complete log shows a clean pass with
///   nothing failed or skipped, and no later run covering those files failed.
///
/// What it cannot prove is that a paired regression asserts the same scenario as its probe: the pairing is the caller's
/// assertion, recorded as such. A genuinely unresolved failure, an unrelated pass, a changed artifact or a contradicting run
/// each make it refuse (or lapse).
Map<String, Object?> verifySupersededProbe({
  required Execution e,
  required String root,
  required Map<String, Object?> x,
  required ReviewEvent event,
  required List<Map<String, Object?>> checks,
  required ReviewEventIndex ix,
  required Map<String, String> commands,
  required Set<String> changed,
}) {
  final started = e.startedAt!, finished = e.finishedAt!;
  final target = checks.where((c) => c['derived_from'] == null && 'ev_${c['seq']}' == event.id).firstOrNull;
  if (target == null || target['kind'] != 'test') throw StateError('${event.id} is not a test run the Bridge recorded.');
  if (!const ['failed', 'command_error', 'unknown'].contains(target['status'])) throw StateError('${event.id} is ${target['status']}, not a failed or unverifiable run.');
  final probe = (x['probe'] as Map?) ?? const {};
  String inside(Object? path, String what) {
    final raw = '${path ?? ''}'.trim();
    final rel = raw.startsWith('/') ? _relative(root, raw) : raw;
    if (rel == null || rel.isEmpty) throw StateError('$what must name a file inside the project.');
    return rel;
  }

  File read(String rel) => File(resolveInside(root, rel));
  DateTime written(String rel, String what) {
    final f = read(rel);
    if (!f.existsSync()) throw StateError('$what ($rel) is missing.');
    final at = f.lastModifiedSync();
    if (at.isBefore(started) || at.isAfter(finished)) throw StateError('$what ($rel) was written ${at.toUtc().toIso8601String()}, outside this execution (${started.toUtc().toIso8601String()} to ${finished.toUtc().toIso8601String()}).');
    return at;
  }

  final probeRel = inside(probe['path'], 'probe.path');
  final probePath = normalizeTestPath(probeRel);

  // 1. The target ran exactly the probe file.
  final command = commands[event.toolUseId] ?? '';
  if (command.isEmpty) throw StateError('The command of ${event.id} is not retained.');
  final ran = <String>{};
  for (final m in RegExp(r'\b(?:flutter|dart)\s+test\b([^;&|>\n]*)').allMatches(command)) {
    for (final arg in m.group(1)!.trim().split(RegExp(r'\s+')).where((a) => a.isNotEmpty)) {
      if (arg.startsWith('-')) throw StateError('${event.id} used a test option ($arg); only a plain run of the probe file can be superseded.');
      ran.add(normalizeTestPath(arg));
    }
  }
  if (ran.length != 1 || ran.first != probePath) throw StateError('${event.id} did not run exactly $probePath (it ran ${ran.isEmpty ? 'no named test file' : ran.join(', ')}).');

  // 2. The probe source the execution wrote, and the cases it defines.
  final writes = [
    for (final c in commands.values)
      if (RegExp(r'cat\s*>\s*' + RegExp.escape(probePath) + r"\s*<<-?\s*['\x22]?(\w+)").hasMatch(c)) c,
  ];
  if (writes.isEmpty) throw StateError('No command of this execution wrote $probePath.');
  final executed = {for (final w in writes) ..._testNames(w)};
  final sourcePath = inside(probe['source'], 'probe.source');
  written(sourcePath, 'The retained probe source');
  final sourceBytes = read(sourcePath).readAsBytesSync();
  final cases = _testNames(utf8.decode(sourceBytes, allowMalformed: true));
  if (cases.isEmpty) throw StateError('The retained probe source defines no test case.');
  if (!_same(executed, cases)) throw StateError('The retained probe source does not match the probe this execution wrote (${(cases.difference(executed).length + executed.difference(cases).length)} case(s) differ).');

  // 3. Every failure of the target belongs to the probe's own cases.
  final output = '${ix.fullOutput(event, 0, event.outputChars ?? 0)?['text'] ?? event.output ?? ''}';
  for (final line in const LineSplitter().convert(output).where((l) => l.trimRight().endsWith('[E]'))) {
    final body = line.trimRight().substring(0, line.trimRight().length - 3).trimRight();
    final ownCase = cases.any(body.endsWith);
    final ownLoad = RegExp(r'loading .*' + RegExp.escape(probePath.split('/').last) + r'$').hasMatch(body);
    if (!ownCase && !ownLoad) throw StateError('${event.id} shows a failure that does not belong to the probe: "${_clip(body)}".');
  }
  final failed = target['failed'];
  if (failed is int && failed > cases.length) throw StateError('${event.id} reports $failed failures, more than the probe\'s ${cases.length} cases.');

  // 4. The probe is gone from the project and was never part of the delivered change.
  if (read(probeRel).existsSync()) throw StateError('The probe file $probeRel still exists in the project.');
  if (changed.contains(probeRel)) throw StateError('The execution\'s change set still contains $probeRel.');

  // 5. The retained pre-fix log shows every case red.
  final logPath = inside(probe['before_fix_log'], 'probe.before_fix_log');
  written(logPath, 'The retained pre-fix log');
  final logBytes = read(logPath).readAsBytesSync();
  final logText = utf8.decode(logBytes, allowMalformed: true);
  if (!logText.contains('Some tests failed')) throw StateError('The retained pre-fix log does not show a failed run.');
  final red = <String>{
    for (final line in const LineSplitter().convert(logText).where((l) => l.trimRight().endsWith('[E]')))
      ...cases.where(line.trimRight().substring(0, line.trimRight().length - 3).trimRight().endsWith),
  };
  if (!_same(red, cases)) throw StateError('The retained pre-fix log does not show every probe case failing (${cases.difference(red).length} not red).');

  // 6. Exact coverage: every probe case paired once with an existing regression test written in this execution.
  final pairs = (x['coverage'] as List? ?? const []).whereType<Map>().toList();
  final byCase = <String, Map>{};
  for (final p in pairs) {
    final name = '${p['probe_case'] ?? ''}';
    if (byCase.containsKey(name)) throw StateError('Probe case "$name" is paired more than once.');
    byCase[name] = p;
  }
  if (!_same(byCase.keys.toSet(), cases)) {
    throw StateError('The pairing is not exact: ${cases.difference(byCase.keys.toSet()).length} probe case(s) unpaired and ${byCase.keys.toSet().difference(cases).length} named that the probe does not define.');
  }
  final regressions = <Map<String, Object?>>[];
  final texts = <String, String>{};
  final modified = <String, DateTime>{};
  for (final name in cases.toList()..sort()) {
    final regression = (byCase[name]!['regression'] as Map?) ?? const {};
    final fileRel = inside(regression['file'], 'regression.file');
    final file = normalizeTestPath(fileRel);
    final test = '${regression['test'] ?? ''}';
    if (test.isEmpty) throw StateError('Probe case "$name" names no regression test.');
    if (file == probePath) throw StateError('Probe case "$name" is paired with the probe itself.');
    modified[file] = written(fileRel, 'The regression file');
    final text = texts[fileRel] ??= utf8.decode(read(fileRel).readAsBytesSync(), allowMalformed: true);
    if (!RegExp(r'''\b(?:test|testWidgets)\(\s*['"]''' + RegExp.escape(test) + r'''['"]''').hasMatch(text)) throw StateError('$file defines no test named "$test".');
    regressions.add({
      'probe_case': name,
      'file': file,
      'test': test,
      'file_sha256': sha256.convert(utf8.encode(text)).toString(),
    });
  }

  // 7. A later Bridge-verified passing run covers each regression file; its retained complete log shows the tests ran.
  final supportIds = [for (final id in (x['supporting_event_ids'] as List? ?? const [])) '$id'];
  if (supportIds.isEmpty) throw StateError('Name at least one later Bridge-verified passing test run (supporting_event_ids).');
  final supports = <Map<String, Object?>>[];
  for (final id in supportIds) {
    final c = checks.where((c) => 'ev_${c['seq']}' == id && c['kind'] == 'test' && c['negative_control'] == null).firstOrNull;
    if (c == null || c['status'] != 'passed') throw StateError('$id is not a Bridge-verified passing test run.');
    if ((c['seq'] as int) <= (target['seq'] as int)) throw StateError('$id did not run after ${event.id}.');
    supports.add(c);
  }
  final covering = <String, Map<String, Object?>>{};
  for (final file in modified.keys) {
    final by = supports.where((c) => checkCoversTestFile(c, file)).firstOrNull;
    if (by == null) throw StateError('No named run covers $file; an unrelated passing run does not supersede the probe.');
    covering[file] = by;
    final ranAt = ix.events.where((v) => v.id == 'ev_${by['seq']}').firstOrNull?.ts;
    final at = ranAt == null ? null : DateTime.tryParse(ranAt);
    if (at == null) throw StateError('ev_${by['seq']} has no timestamp, so the file cannot be shown unchanged since it ran.');
    if (modified[file]!.isAfter(at)) throw StateError('$file was modified ${modified[file]!.toUtc().toIso8601String()}, after the covering run ev_${by['seq']} (${at.toUtc().toIso8601String()}).');
    for (final later in checks.where((c) => c['kind'] == 'test' && (c['seq'] as int) > (by['seq'] as int) && const ['failed', 'command_error', 'unknown'].contains(c['status']) && c['resolution'] == null)) {
      if (checkCoversTestFile(later, file)) throw StateError('ev_${later['seq']} ran $file after the covering run and did not pass.');
    }
  }
  // The retained complete log of the covering run: a clean pass with nothing failed and nothing skipped. (A compact test log
  // names only the test running at each moment, so individual test names are not expected in it; the covering run's scope is
  // what ties each regression file to it.)
  final logs = <Map<String, Object?>>[];
  final artifacts = [for (final a in (x['supporting_artifacts'] as List? ?? const []).whereType<Map>()) inside(a['path'], 'supporting_artifacts.path')];
  if (artifacts.isEmpty) throw StateError('Name the retained complete log of the passing run (supporting_artifacts).');
  for (final rel in artifacts) {
    written(rel, 'The retained log of the passing run');
    final bytes = read(rel).readAsBytesSync();
    final lines = const LineSplitter().convert(utf8.decode(bytes, allowMalformed: true));
    final base = rel.split('/').last;
    if (!supports.any((c) => (commands[ix.events.where((v) => v.id == 'ev_${c['seq']}').firstOrNull?.toolUseId] ?? '').contains(base))) throw StateError('No named passing run wrote $base.');
    final pass = lines.where((l) => l.contains('All tests passed!')).lastOrNull;
    if (pass == null) throw StateError('$rel does not show a complete passing run.');
    if (lines.any((l) => l.trimRight().endsWith('[E]'))) throw StateError('$rel shows a test that failed.');
    if (RegExp(r'\+\d+ ~\d+').hasMatch(pass)) throw StateError('$rel shows skipped tests, so a regression may not have run.');
    logs.add({'path': rel, 'sha256': sha256.convert(bytes).toString(), 'summary': pass.replaceFirst(RegExp(r'^\s*\d+:\d+ '), '').trim()});
  }

  return {
    'target_event': event.id,
    'probe_path': probePath,
    'probe_removed': true,
    'probe_source_sha256': sha256.convert(sourceBytes).toString(),
    'before_fix_log_sha256': sha256.convert(logBytes).toString(),
    'probe_cases': cases.toList()..sort(),
    'regressions': regressions,
    'covering_runs': {for (final f in covering.keys.toList()..sort()) f: 'ev_${covering[f]!['seq']}'},
    'passing_logs': logs,
    'pairing_asserted_by_caller': true,
    'basis': 'Verified: exact case pairing, the regression tests exist and were written in this execution, they ran and passed in a later covering run, nothing was edited after it and no later run of those files failed. Not verified: that each regression asserts the same scenario as its probe.',
  };
}

Set<String> _testNames(String source) => {
  for (final m in RegExp(r'''\btest\(\s*(['"])(.*?)\1\s*,''').allMatches(source)) m.group(2)!,
};

bool _same(Set<String> a, Set<String> b) => a.length == b.length && a.containsAll(b);

String? _relative(String root, String path) {
  final prefix = root.endsWith('/') ? root : '$root/';
  return path.startsWith(prefix) ? path.substring(prefix.length) : null;
}

String _clip(String s) => s.length <= 80 ? s : '${s.substring(0, 80)}…';
