import 'dart:convert';
import 'dart:io';

import '../testing/test_ledger.dart';

/// The per-file results of a `bridge_test` run, read from the JSON report
/// and manifest the Bridge's own runner wrote into the execution's
/// `test_runs/` folder (by run number, never from a path in the output).
///
/// A file is `pass` only when the runner completed it with no failure and
/// its inputs (the test and everything it imports) hashed the same before
/// and after the run, so the result belongs to one code version; a file
/// whose inputs changed mid-run is `unconfirmed`. A failure is `fail`
/// whatever happened to its inputs.
///
/// Null when the run's report or manifest is missing, unreadable or names
/// another execution: then the check keeps only its summary counts.
Map<String, Object?>? bridgeTestRun(
  String executionDir,
  String executionId,
  int run,
  String projectRoot,
) {
  final dir = testRunsDir(executionDir);
  final report = File('$dir/$run.json');
  final manifestFile = File('$dir/$run.manifest.json');
  if (!report.existsSync() || !manifestFile.existsSync()) return null;
  final Map manifest;
  final Map<String, Map<String, Object?>> results;
  try {
    manifest = jsonDecode(manifestFile.readAsStringSync()) as Map;
    results = TestLedger.parseReport(report, projectRoot);
  } catch (_) {
    return null;
  }
  if (manifest['execution_id'] != executionId) return null;
  // Package identity is preserved: files keep the paths exactly as the report named them (relative to the runner's root), never
  // reduced to their test/ part, so `frontend/test/a_test.dart` and `test/a_test.dart` stay two tests. The manifest alone can
  // prove which root those paths are relative to: it must record the runner's root, and that root must be the project root.
  final recorded = manifest['root'];
  String resolved(String p) {
    try {
      return Directory(p).resolveSymbolicLinksSync();
    } on FileSystemException {
      return p;
    }
  }

  final rootProven =
      recorded is String &&
      recorded.isNotEmpty &&
      resolved(recorded) == resolved(projectRoot);
  Map<String, Object?> exact(Object? m) => {
    for (final MapEntry(:key, :value) in ((m as Map?) ?? const {}).entries)
      '$key': value,
  };
  final before = exact(manifest['inputs_before']);
  final after = exact(manifest['inputs_after']);
  final files = <String, String>{};
  final failing = <String>[];
  var changed = 0;
  for (final MapEntry(key: path, value: r) in results.entries) {
    final f = path;
    final stable = before[f] != null && before[f] == after[f];
    if (!stable) changed++;
    final failed = (r['failed'] as int?) ?? 0;
    files[f] = failed > 0
        ? 'fail'
        : r['complete'] != true || !stable
        ? 'unconfirmed'
        : ((r['passed'] as int?) ?? 0) > 0
        ? 'pass'
        : ((r['skipped'] as int?) ?? 0) > 0
        ? 'skipped'
        : 'unconfirmed';
    for (final name in (r['failing'] as List?) ?? const []) {
      failing.add('$f: $name');
    }
  }
  return {
    'files': files,
    'full_suite': manifest['full'] == true,
    // Present only when the manifest itself proves the root; never inferred.
    if (rootProven) 'files_root': '.',
    'failing_tests': failing.take(50).toList(),
    'inputs_changed_during_run': changed,
    'negative_control': manifest['negative_control'],
  };
}
