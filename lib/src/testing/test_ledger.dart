import 'dart:convert';
import 'dart:io';

import 'test_impact.dart';

/// Where `bridge_test` keeps its files for one execution (inside the
/// bridge's own execution directory, never in the project).
String testRunsDir(String executionDir) => '$executionDir/test_runs';
String testPlansDir(String executionDir) => '$executionDir/test_plans';
String ledgerPath(String stateDir, String projectId) =>
    '$stateDir/test_ledger/$projectId.json';

/// Verified per-test-file results keyed by input fingerprint. Only the
/// bridge writes it, after an execution finishes, from the runner's JSON
/// reports; `bridge_test plan` reads it to offer reuse of a verified pass
/// whose inputs are byte-identical.
class TestLedger {
  TestLedger(this.path);

  final String path;

  Map<String, Map<String, Object?>> read() {
    final f = File(path);
    if (!f.existsSync()) return {};
    try {
      final j = jsonDecode(f.readAsStringSync()) as Map;
      return {
        for (final e in ((j['entries'] as Map?) ?? const {}).entries)
          '${e.key}': (e.value as Map).cast<String, Object?>(),
      };
    } catch (_) {
      return {};
    }
  }

  void _write(Map<String, Map<String, Object?>> entries) {
    final f = File(path)..parent.createSync(recursive: true);
    final tmp = File('$path.tmp')
      ..writeAsStringSync(
        const JsonEncoder.withIndent(' ').convert({'entries': entries}),
      );
    tmp.renameSync(f.path);
  }

  /// Records the results of every `bridge_test run` of an execution whose
  /// inputs did not change while it ran and still match the files when the
  /// execution finished (fingerprints recomputed by the bridge itself).
  /// Returns one summary per run.
  List<Map<String, Object?>> ingest({
    required String executionId,
    required String executionDir,
    required TestImpact impact,
  }) {
    final runs = readRuns(executionDir, impact.root);
    if (runs.isEmpty) return runs;
    final entries = read();
    for (final r in runs) {
      // A negative control ran a selection that is meant to fail: it says
      // nothing about the file as a whole.
      if (r['negative_control'] != null) continue;
      final files = (r['files'] as Map).cast<String, Map>();
      final before = ((r['inputs_before'] as Map?) ?? const {})
          .cast<String, Object?>();
      final after = ((r['inputs_after'] as Map?) ?? const {})
          .cast<String, Object?>();
      for (final MapEntry(key: file, value: res) in files.entries) {
        final hash = before[file];
        if (hash == null ||
            hash != after[file] ||
            res['complete'] != true ||
            impact.inputsHash(file) != hash) {
          // Inputs changed mid-run or later in the task, or the suite did
          // not finish: the result says nothing about the final files.
          r['not_recorded'] = [...?(r['not_recorded'] as List?), file];
          continue;
        }
        entries[file] = {
          'inputs_hash': hash,
          'result': res['failed'] == 0 ? 'passed' : 'failed',
          'passed': res['passed'],
          'failed': res['failed'],
          'skipped': res['skipped'],
          'at': r['finished_at'],
          'execution_id': executionId,
          'run': r['run'],
        };
      }
    }
    _write(entries);
    return runs;
  }

  /// Every run manifest of an execution with per-file results parsed from
  /// its JSON report (by the bridge, not taken from the manifest).
  static List<Map<String, Object?>> readRuns(
    String executionDir,
    String projectRoot,
  ) {
    final dir = Directory(testRunsDir(executionDir));
    if (!dir.existsSync()) return [];
    final out = <Map<String, Object?>>[];
    final manifests =
        dir
            .listSync()
            .whereType<File>()
            .where((f) => f.path.endsWith('.manifest.json'))
            .toList()
          ..sort((a, b) => a.path.compareTo(b.path));
    for (final m in manifests) {
      try {
        final j = (jsonDecode(m.readAsStringSync()) as Map)
            .cast<String, Object?>();
        final report = File('${dir.path}/${j['run']}.json');
        out.add({
          ...j,
          'files': report.existsSync()
              ? parseReport(report, projectRoot)
              : const <String, Map>{},
        });
      } catch (_) {
        continue;
      }
    }
    return out;
  }

  /// Per-test-file counts from a `--reporter json` stream.
  static Map<String, Map<String, Object?>> parseReport(
    File report,
    String projectRoot,
  ) {
    final suites = <int, String>{};
    final testSuite = <int, int>{};
    final names = <int, String>{};
    final files = <String, Map<String, Object?>>{};
    var done = false;
    Map<String, Object?> of(String path) => files.putIfAbsent(
      path,
      () => {'passed': 0, 'failed': 0, 'skipped': 0, 'failing': <String>[]},
    );
    for (final line in report.readAsLinesSync()) {
      if (!line.startsWith('{')) continue;
      final Object? j;
      try {
        j = jsonDecode(line);
      } on FormatException {
        continue;
      }
      if (j is! Map) continue;
      switch (j['type']) {
        case 'suite':
          final s = j['suite'] as Map;
          var path = '${s['path']}';
          if (path.startsWith('$projectRoot/')) {
            path = path.substring(projectRoot.length + 1);
          }
          suites[s['id'] as int] = path;
          of(path);
        case 'testStart':
          final t = j['test'] as Map;
          testSuite[t['id'] as int] = t['suiteID'] as int;
          names[t['id'] as int] = '${t['name']}';
        case 'testDone':
          if (j['hidden'] == true) continue;
          final path = suites[testSuite[j['testID']]];
          if (path == null) continue;
          final f = of(path);
          final key = j['skipped'] == true
              ? 'skipped'
              : (j['result'] == 'success' ? 'passed' : 'failed');
          f[key] = (f[key] as int) + 1;
          if (key == 'failed' && (f['failing'] as List).length < 50) {
            (f['failing'] as List).add(names[j['testID']] ?? '?');
          }
        case 'done':
          done = true;
      }
    }
    for (final f in files.values) {
      f['complete'] = done;
    }
    return files;
  }

  /// Checks a plan's reuse claims against the ledger and the inputs as
  /// they are now: valid only when the ledger's verified pass has the same
  /// fingerprint as the plan and the current files.
  static List<Map<String, Object?>> verifyReuse({
    required String executionDir,
    required Map<String, Map<String, Object?>> ledger,
    required TestImpact impact,
    required Set<String> ranFresh,
  }) {
    final dir = Directory(testPlansDir(executionDir));
    if (!dir.existsSync()) return [];
    final claims = <String, Map<String, Object?>>{};
    for (final f in dir.listSync().whereType<File>()) {
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map;
        for (final t in ((j['tests'] as List?) ?? const []).cast<Map>()) {
          if (t['decision'] == 'reuse') {
            claims['${t['file']}'] = t.cast<String, Object?>();
          }
        }
      } catch (_) {
        continue;
      }
    }
    return [
      for (final MapEntry(key: file, value: c) in claims.entries)
        if (!ranFresh.contains(file))
          () {
            final entry = ledger[file];
            final now = impact.inputsHash(file);
            final ok =
                entry != null &&
                entry['result'] == 'passed' &&
                entry['inputs_hash'] == c['inputs_hash'] &&
                now == c['inputs_hash'] &&
                !impact.hasDynamicInputs(file);
            return {
              'file': file,
              'status': ok ? 'reused_verified' : 'reuse_invalid',
              'verified_in': entry?['execution_id'],
              'verified_at': entry?['at'],
              'basis': ok
                  ? 'A verified pass recorded by the bridge for byte-identical '
                        'inputs (imports, named data, config, toolchain).'
                  : 'The inputs changed after the earlier pass (or no '
                        'verified pass exists); this test was not re-run.',
            };
          }(),
    ];
  }
}

/// What a negative-control run showed ([negativeControlVerdict]).
typedef NegativeControlVerdict = ({
  int ran,
  List<String> failedAsExpected,
  List<String> problems,
});

/// Reads a `--reporter json` stream of a negative control: the tests whose
/// name contains [name] must all have run, declare themselves negative
/// controls (their name says "negative control") and failed, each with an
/// error message containing [reason], and the run must have completed. Every way
/// it falls short is a problem: no matching test, an unexpected pass, a
/// skip, a failure for another reason, an incomplete run.
NegativeControlVerdict negativeControlVerdict(
  File report, {
  required String name,
  required String reason,
}) {
  final names = <int, String>{};
  final errors = <int, StringBuffer>{};
  final done = <int, String>{};
  var complete = false;
  for (final line in report.readAsLinesSync()) {
    if (!line.startsWith('{')) continue;
    final Object? j;
    try {
      j = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (j is! Map) continue;
    switch (j['type']) {
      case 'testStart':
        final t = j['test'] as Map;
        names[t['id'] as int] = '${t['name']}';
      case 'error':
        (errors[j['testID'] as int] ??= StringBuffer()).writeln(
          '${j['error']}',
        );
      case 'testDone':
        if (j['hidden'] == true) continue;
        final id = j['testID'] as int;
        done[id] = j['skipped'] == true ? 'skipped' : '${j['result']}';
      case 'done':
        complete = true;
    }
  }
  final matched = [
    for (final id in done.keys)
      if (names[id]?.contains(name) ?? false) id,
  ];
  final expected = <String>[];
  final problems = <String>[
    if (!complete) 'the run did not complete',
    if (matched.isEmpty) 'no test named "$name" ran',
  ];
  for (final id in matched) {
    final n = names[id]!;
    final message = errors[id]?.toString() ?? '';
    // Declared in the test's own source (reviewable in the diff), so an
    // ordinary test cannot be relabelled as an intentional failure.
    if (!n.toLowerCase().contains('negative control')) {
      problems.add(
        '"$n" is not declared as a negative control (its name must say '
        '"negative control")',
      );
      continue;
    }
    switch (done[id]) {
      case 'success':
        problems.add('"$n" passed unexpectedly');
      case 'skipped':
        problems.add('"$n" was skipped');
      case _ when !message.contains(reason):
        final first = message.trim().split('\n').first;
        problems.add(
          '"$n" failed for another reason: '
          '${first.length > 160 ? '${first.substring(0, 160)}…' : first}',
        );
      case _:
        expected.add(n);
    }
  }
  return (ran: matched.length, failedAsExpected: expected, problems: problems);
}
