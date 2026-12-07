import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../config.dart';
import '../execution/execution.dart';
import '../security/paths.dart';

const _maxArtifactBytes = 200 * 1024 * 1024;
const _maxNames = 200;
const _maxFailureDetails = 100;

final _jsonReportTarget = RegExp(
  r'''(?:--reporter[ =]json|-r\s*json)[^;&|>]*>\s*("[^"]+"|'[^']+'|[^\s;&|)]+)''',
);
final _fileReporter = RegExp(
  r'''--file-reporter[ =]["']?json:([^\s"';&|)]+)''',
);
final _assignment = RegExp(
  r'''(?:^|[\s;&(])([A-Za-z_][A-Za-z0-9_]*)=([^\s;&|"'$`()]+)''',
);

/// The JSON test report a command writes to, with simple `$VAR` / `${VAR}`
/// references resolved from plain assignments in the same command. Null
/// when there is none or it cannot be resolved without guessing.
String? reportPathFrom(String command) {
  final m =
      _jsonReportTarget.firstMatch(command) ??
      _fileReporter.firstMatch(command);
  if (m == null) return null;
  var path = m[1]!;
  if (path.startsWith('"') || path.startsWith("'")) {
    path = path.substring(1, path.length - 1);
  }
  final vars = {for (final a in _assignment.allMatches(command)) a[1]!: a[2]!};
  path = path.replaceAllMapped(
    RegExp(r'\$\{?([A-Za-z_][A-Za-z0-9_]*)\}?'),
    (v) => vars[v[1]] ?? v[0]!,
  );
  return path.contains(r'$') ? null : path;
}

/// Reads Flutter/Dart `--reporter json` reports, but only from locations
/// the user approved: a configured test-artifact directory, or inside the
/// project when the file was written during this execution. Results are
/// cached by path, size and modification time.
class TestArtifactReader {
  final Map<String, (String, Map<String, Object?>)> _cache = {};

  /// Error messages and stack traces of failing tests, by report path.
  /// Kept apart from [read]'s result so dashboard summaries stay small.
  final Map<String, List<Map<String, Object?>>> _failures = {};

  /// Failure details (name, error, stack trace) from the report [command]
  /// wrote, under the same location rules as [read]. Empty when the report
  /// is not readable or has no failures.
  Future<List<Map<String, Object?>>> failures(
    String command,
    Execution e,
    ProjectConfig project,
  ) async {
    final r = await read(command, e, project);
    return _failures[r['_real']] ?? const [];
  }

  Future<Map<String, Object?>> read(
    String command,
    Execution e,
    ProjectConfig project,
  ) async {
    final raw = reportPathFrom(command);
    if (raw == null) {
      return {'status': 'none'};
    }
    if (!raw.startsWith('/') && RegExp(r'(^|[\s;&(])cd\s').hasMatch(command)) {
      return _info(
        raw,
        'not_read',
        'Relative path after `cd`; location ambiguous.',
      );
    }
    final abs = raw.startsWith('/') ? raw : '${project.path}/$raw';
    final file = File(abs);
    if (!file.existsSync()) {
      return _info(raw, 'missing', 'The report file no longer exists.');
    }
    final real = file.resolveSymbolicLinksSync();
    final stat = file.statSync();
    final inRoot = project.testArtifactRoots.any(
      (r) => real == r || real.startsWith('$r/'),
    );
    final inProject = real.startsWith('${project.path}/');
    final start = e.startedAt?.subtract(const Duration(minutes: 1));
    final end = (e.finishedAt ?? DateTime.now().toUtc()).add(
      const Duration(minutes: 5),
    );
    final writtenDuringRun =
        start != null &&
        stat.modified.toUtc().isAfter(start) &&
        stat.modified.toUtc().isBefore(end);
    if (!inRoot && !inProject) {
      return _info(
        raw,
        'not_allowed',
        'Outside the approved locations (add its directory to the '
            "project's test_artifact_roots to let the bridge read it).",
      );
    }
    if (!writtenDuringRun) {
      return _info(
        raw,
        'stale',
        'The file was not written during this execution.',
      );
    }
    final rel = inProject ? real.substring(project.path.length + 1) : real;
    if (inProject && looksSecret(rel)) {
      return _info(raw, 'not_allowed', 'Looks like a credentials file.');
    }
    if (stat.type != FileSystemEntityType.file ||
        stat.size > _maxArtifactBytes) {
      return _info(
        raw,
        'not_read',
        'Not a regular file or larger than 200 MB.',
      );
    }
    final key = '$real|${stat.size}|${stat.modified.millisecondsSinceEpoch}';
    final cached = _cache[real];
    if (cached != null && cached.$1 == key) {
      return {...cached.$2, '_real': real};
    }
    final failures = <Map<String, Object?>>[];
    final parsed = await _parse(file, raw, failures);
    parsed['baseline'] = _baseline(parsed, project);
    parsed['modified_at'] = stat.modified.toUtc().toIso8601String();
    _cache[real] = (key, parsed);
    _failures[real] = failures;
    return {...parsed, '_real': real};
  }

  static Map<String, Object?> _info(String path, String status, String note) =>
      {'path': path, 'status': status, 'note': note};

  static Future<Map<String, Object?>> _parse(
    File f,
    String path,
    List<Map<String, Object?>> failures,
  ) async {
    final names = <int, String>{};
    final errors = <int, List<Map<String, String>>>{};
    final failing = <String>[];
    var passed = 0, failed = 0, skipped = 0, events = 0;
    bool? success;
    await for (final line
        in f
            .openRead()
            .transform(utf8.decoder)
            .transform(const LineSplitter())) {
      if (!line.startsWith('{')) continue;
      final Object? j;
      try {
        j = jsonDecode(line);
      } on FormatException {
        continue;
      }
      if (j is! Map) continue;
      events++;
      switch (j['type']) {
        case 'testStart':
          final t = j['test'];
          if (t is Map && t['id'] is int) {
            names[t['id'] as int] = '${t['name']}';
          }
        case 'error':
          final id = j['testID'];
          if (id is int && errors.length < _maxFailureDetails * 2) {
            (errors[id] ??= []).add({
              'error': _clipText('${j['error'] ?? ''}', 2000),
              'stack': _clipText('${j['stackTrace'] ?? ''}', 3000),
            });
          }
        case 'testDone':
          if (j['hidden'] == true) continue;
          if (j['skipped'] == true) {
            skipped++;
          } else if (j['result'] == 'success') {
            passed++;
          } else {
            failed++;
            final n = names[j['testID']];
            if (n != null && failing.length < _maxNames * 5) failing.add(n);
            if (failures.length < _maxFailureDetails) {
              final errs = errors[j['testID']] ?? const [];
              failures.add({
                'name': n ?? 'test ${j['testID']}',
                'error': errs.isEmpty ? null : errs.first['error'],
                'stack_trace': errs.isEmpty ? null : errs.first['stack'],
                if (errs.length > 1) 'more_errors': errs.length - 1,
              });
            }
          }
        case 'done':
          success = j['success'] as bool?;
      }
    }
    if (events == 0) {
      return _info(path, 'unparseable', 'No JSON test events in the file.');
    }
    return {
      'path': path,
      'status': success == null
          ? 'incomplete'
          : (success && failed == 0 ? 'passed' : 'failed'),
      'passed': passed,
      'failed': failed,
      'skipped': skipped,
      'failing_tests': failing.take(_maxNames).toList(),
      'failing_names_captured': failing.length,
      if (success == null)
        'note':
            'The report has no final "done" event (run interrupted or still writing).',
    };
  }

  static Map<String, Object?> _baseline(
    Map<String, Object?> parsed,
    ProjectConfig p,
  ) {
    final rel = p.testBaselineFile;
    if (rel == null) {
      return {
        'configured': false,
        'verified': false,
        'note':
            'No test baseline is configured for this project, so whether '
            'these failures match an earlier baseline is unverified.',
      };
    }
    final File f;
    try {
      f = File(resolveInside(p.path, rel));
    } on PathDeniedException catch (e) {
      return {'configured': true, 'verified': false, 'note': e.message};
    }
    if (!f.existsSync()) {
      return {
        'configured': true,
        'verified': false,
        'note': 'Baseline file $rel is missing.',
      };
    }
    final text = f.readAsStringSync();
    final Set<String> base;
    try {
      base = text.trimLeft().startsWith('[')
          ? (jsonDecode(text) as List).map((x) => '$x').toSet()
          : text
                .split('\n')
                .map((l) => l.trim())
                .where((l) => l.isNotEmpty)
                .toSet();
    } on FormatException {
      return {
        'configured': true,
        'verified': false,
        'note': 'Baseline file is not valid.',
      };
    }
    final failing = ((parsed['failing_tests'] as List?) ?? const [])
        .cast<String>()
        .toSet();
    // Only a complete list of failing names can be compared reliably.
    final complete =
        parsed['failing_names_captured'] == parsed['failed'] &&
        failing.length == parsed['failed'];
    final added = failing.difference(base).toList()..sort();
    final fixed = base.difference(failing).toList()..sort();
    return {
      'configured': true,
      'verified': complete,
      'file': rel,
      'baseline_count': base.length,
      'matches': complete && added.isEmpty && fixed.isEmpty,
      'new_failures': added.take(50).toList(),
      'no_longer_failing': fixed.take(50).toList(),
      if (!complete) 'note': 'Too many failures to compare completely.',
    };
  }
}

String _clipText(String s, int n) => s.length <= n
    ? s
    : '${s.substring(0, n)}… [${s.length - n} more characters]';

/// The exact identities of a Flutter/Dart JSON test report: every failing test as `<suite path>: <name>` with the
/// sha256 of its complete error text, whether the run ended (`done`) and its verdict. Read as events, never from counts
/// or prose: two reports describe the same failures only when every identity and every error text is equal.
({Map<String, String> failures, Map<String, String> texts, bool? success, int passed, int total}) reportIdentities(File f) {
  final suites = <int, String>{};
  final tests = <int, String>{};
  final errors = <int, StringBuffer>{};
  final failing = <int>{};
  var passed = 0, total = 0;
  bool? success;
  for (final line in f.readAsLinesSync()) {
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
        final s = j['suite'];
        if (s is Map && s['id'] is int) suites[s['id'] as int] = '${s['path']}';
      case 'testStart':
        final t = j['test'];
        if (t is Map && t['id'] is int) tests[t['id'] as int] = '${suites[t['suiteID']] ?? '?'}: ${t['name']}';
      case 'error':
        if (j['testID'] is int) (errors[j['testID'] as int] ??= StringBuffer()).writeln('${j['error']}');
      case 'testDone':
        if (j['hidden'] == true || j['skipped'] == true) continue;
        total++;
        if (j['result'] == 'success') {
          passed++;
        } else {
          failing.add(j['testID'] as int);
        }
      case 'done':
        success = j['success'] as bool?;
    }
  }
  return (
    failures: {for (final id in failing) tests[id] ?? 'test $id': sha256.convert(utf8.encode('${errors[id] ?? ''}')).toString()},
    texts: {for (final id in failing) tests[id] ?? 'test $id': '${errors[id] ?? ''}'},
    success: success,
    passed: passed,
    total: total,
  );
}
