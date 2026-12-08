import 'dart:convert';
import 'dart:io';

/// Outcome of a test, analyze, format-check or build command.
///
/// Status is one of:
/// - `passed` / `failed`: confirmed by the tool's own output (summary line,
///   machine-readable result, analyzer verdict) or by the exit status of a
///   plain, unwrapped invocation of the tool;
/// - `running`: no result recorded yet;
/// - `cancelled`: the command was interrupted or timed out;
/// - `command_error`: the shell command failed but nothing verifies a test
///   result (the failure may come from a wrapper such as grep or tail);
/// - `unknown`: no trustworthy evidence either way.
class ValidationOutcome {
  ValidationOutcome(
    this.status, {
    required this.basis,
    this.passed,
    this.failed,
    this.skipped,
    this.issues,
    this.errors,
    this.warnings,
    this.infos,
    this.files,
    this.testRun,
    this.negativeControl,
    this.scope,
    this.analyzer,
    this.failureFamily,
    this.tests,
    this.wrongCommand,
  });

  final String status;
  final String basis;
  final int? passed, failed, skipped, issues, errors, warnings, infos;

  /// Per test file, the runner's own result (`pass`, `fail`, `skipped`,
  /// `unconfirmed`), normalized to project-relative paths, when the runner
  /// reported files. It is what the run actually covered: failure
  /// resolution uses it instead of the command text.
  final Map<String, String>? files;

  /// The `bridge_test` run number whose JSON report and manifest the Bridge
  /// keeps in the execution's own `test_runs/` folder. The Bridge reads the
  /// per-file results and input hashes from there (never from a path the
  /// output names), so coverage does not depend on the command text.
  final int? testRun;

  /// A `bridge_test expect-fail` run: whether the runner confirmed that the
  /// named tests failed for the stated reason. Its verdict is about the
  /// negative control, never a pass of the tests it ran.
  final Map<String, Object?>? negativeControl;

  /// What a test command named ([testScope]), computed from the complete
  /// command (the stored command text is clipped).
  final Map<String, Object?>? scope;
  final Map<String, Object?>? analyzer;

  /// Which part of a combined command failed: `test`, `analyzer` or
  /// `test_and_analyzer`. Null for a plain single-tool check.
  final String? failureFamily;

  /// The test runner's own verdict inside a combined test + analyzer
  /// command, kept apart from the analyzer's so one cannot invent the other.
  final Map<String, Object?>? tests;

  /// The command could not run because it is the wrong tool for this project (for example `dart test` in a Flutter
  /// package: "Could not find package `test`"): what happened and the working equivalent. Such a run tested nothing, so it
  /// is a command error, never a failed check of the work.
  final Map<String, Object?>? wrongCommand;

  ValidationOutcome _withScope(
    Map<String, Object?>? s, {
    Map<String, Object?>? analyzer,
  }) => ValidationOutcome(
    status,
    basis: basis,
    passed: passed,
    failed: failed,
    skipped: skipped,
    issues: issues,
    errors: errors,
    warnings: warnings,
    infos: infos,
    files: files,
    testRun: testRun,
    negativeControl: negativeControl,
    scope: s,
    analyzer: analyzer,
    failureFamily: failureFamily,
    tests: tests,
    wrongCommand: wrongCommand,
  );

  bool get verified => status == 'passed' || status == 'failed';

  Map<String, Object?> toJson() => {
    'status': status,
    'basis': basis,
    'passed': ?passed,
    'failed': ?failed,
    'skipped': ?skipped,
    'issues': ?issues,
    'errors': ?errors,
    'warnings': ?warnings,
    'infos': ?infos,
    'files': ?files,
    'test_run': ?testRun,
    'negative_control': ?negativeControl,
    'scope': ?scope,
    'analyzer': ?analyzer,
    'failure_family': ?failureFamily,
    'tests': ?tests,
    'wrong_command': ?wrongCommand,
  };
}

final _summaryLine = RegExp(
  r'\+(\d+)(?: ~(\d+))?(?: -(\d+))?: (All tests passed!|Some tests failed\.)',
);
final _pytestSummary = RegExp(r'=+ (.*?(?:passed|failed|error).*?) in [\d.]+s');
final _issuesFound = RegExp(r'(\d+) issues? found');
final _severityLine = RegExp(
  r'^\s*(error|warning|info)\s+[-•]',
  multiLine: true,
);
final _formatted = RegExp(r'Formatted (\d+) files? \((\d+) changed\)');

/// Shell constructs after which an exit status no longer belongs to the
/// tool itself: pipes, sequencing, redirection, substitution, `|| true`.
final _wrapper = RegExp(r'\||;|&&|>|<|`|\$\(');
final _leadingCd = RegExp(r'^\s*cd\s+\S+\s*(?:&&|;)\s*');

/// True when the command is a plain invocation (optionally after `cd x &&` or
/// `cd x;`), so its exit status is the tool's own exit status: a list's status
/// is that of its last command.
bool hasTrustworthyExitStatus(String command) {
  var c = command.trim();
  while (_leadingCd.hasMatch(c)) {
    c = c.replaceFirst(_leadingCd, '');
  }
  return !_wrapper.hasMatch(c);
}

ValidationOutcome validationOutcome(
  String kind,
  String command,
  String output, {
  required bool? isError,
  bool interrupted = false,
  String? startCwd = '.',
  String? projectRoot,
}) {
  final scope = kind == 'test' ? testScope(command, startCwd: startCwd, projectRoot: projectRoot) : null;
  final wrong = kind == 'test' && !interrupted && isError != null
      ? wrongTestCommand(command, output, packageDir: _packageDir(projectRoot, scope?['cwd'] as String?))
      : null;
  final o = wrong != null
      ? ValidationOutcome('command_error', basis: '${wrong['reason']}', wrongCommand: wrong)
      : _validationOutcome(
          kind,
          command,
          output,
          isError: isError,
          interrupted: interrupted,
        );
  // A runner's per-file results are identities only against a PROVEN directory: each reported file is resolved against the
  // directory the run started in. Without one they stay names and prove nothing.
  final cwd = scope?['cwd'];
  if (scope != null && o.files != null && cwd is String && cwd != '(unknown)') {
    String? id(String key) => scopeIdentity(key, cwd, projectRoot);
    final reported = {for (final e in o.files!.entries) ?id(e.key): e.value};
    if (reported.length == o.files!.length) scope['reported'] = reported;
  }
  // A failing run whose command proves no scope (a heredoc, two runner invocations, a variable): the runner's own list of
  // failing tests names what failed. It counts only when the list is complete (exactly as many entries as the runner's
  // summary reports failed) and the directory the runner started in is proven (leading `cd` statements only).
  if (scope != null && scope['known'] == false && o.status == 'failed') {
    final failed = (o.tests?['failed'] as int?) ?? o.failed;
    final listed = runnerListedFailures(output, failed);
    final code = _shellCode(command);
    final cwd = listed == null || code == null ? null : _unparsedRunnerCwd(code, startCwd, projectRoot);
    if (listed != null && cwd != null && cwd != '(unknown)') {
      final ids = [for (final f in listed) ?scopeIdentity(f, cwd, projectRoot)];
      if (ids.length == listed.length) scope['runner_failed'] = {'cwd': cwd, 'ids': ids};
    }
  }
  return o._withScope(
    scope,
    analyzer: analyzerObservation(
      command,
      output,
      interrupted: interrupted,
      startCwd: startCwd,
      projectRoot: projectRoot,
    ),
  );
}

/// The package directory a test run started in: the project root, or the proven directory under it. Null without a root.
String? _packageDir(String? projectRoot, String? cwd) {
  if (projectRoot == null || projectRoot.isEmpty) return null;
  if (cwd == null || cwd == '(unknown)' || cwd == '.') return projectRoot;
  return cwd.startsWith('/') ? cwd : '${projectRoot.replaceFirst(RegExp(r'/+$'), '')}/$cwd';
}

final _isFlutterCache = <String, (DateTime, bool)>{};

/// Whether [dir] holds a Flutter package: its pubspec.yaml depends on the Flutter SDK (`sdk: flutter`).
bool isFlutterPackage(String dir) {
  final f = File('$dir/pubspec.yaml');
  try {
    final modified = f.lastModifiedSync();
    final cached = _isFlutterCache[dir];
    if (cached != null && cached.$1 == modified) return cached.$2;
    final flutter = RegExp(r'^\s+sdk:\s*flutter\s*$', multiLine: true).hasMatch(f.readAsStringSync());
    _isFlutterCache[dir] = (modified, flutter);
    return flutter;
  } on FileSystemException {
    return false;
  }
}

final _dartTestInvocation = RegExp(r'(?:^|[\s;&|(])dart\s+test\b');

/// A test command that could not run at all because it is the wrong tool for the package (2026-11-24): `dart test` in a
/// Flutter package stops with "Could not find package `test` or file `test:test`" before any test runs; `flutter test` is
/// the working equivalent. Detected from the runner's own output and the package's pubspec, never from the command alone.
/// Null when the output shows any test result (then it is judged as usual) or the package is not a Flutter package.
Map<String, Object?>? wrongTestCommand(String command, String output, {required String? packageDir}) {
  if (packageDir == null || !_dartTestInvocation.hasMatch(command)) return null;
  if (!output.contains('Could not find package `test` or file `test:test`')) return null;
  if (_summaryLine.hasMatch(output) || RegExp(r'^\d+:\d+ \+\d+', multiLine: true).hasMatch(output)) return null;
  if (!isFlutterPackage(packageDir)) return null;
  final shown = executableCommand(command);
  final equivalent = shown.replaceFirstMapped(_dartTestInvocation, (m) => m[0]!.replaceFirst(RegExp(r'dart\s+test'), 'flutter test'));
  return {
    'code': 'wrong_command_for_project',
    'reason': 'Wrong command for this project: `dart test` cannot run tests in a Flutter package ("Could not find package `test`"), so no test ran. This is not a failed check of the work. Use `flutter test`.',
    'equivalent': equivalent,
    'package_dir': packageDir,
  };
}

final _dartFailingBlock = RegExp(r'^Failing tests:[ \t]*$', multiLine: true);
final _dartFailingEntry = RegExp(r'^\s+(\S+\.dart): ');
final _pytestFailingEntry = RegExp(r'^(?:FAILED|ERROR) (\S+?\.py)(?:::\S*)?(?:\s|$)', multiLine: true);

/// The distinct test files the runner itself listed as failing (`dart test`'s "Failing tests:" block, pytest's
/// `FAILED`/`ERROR` lines), or null unless the list is complete: exactly [failed] entries, the count the runner's own summary
/// reported. A clipped or partial listing (for example cut by `tail`) proves nothing.
Set<String>? runnerListedFailures(String output, int? failed) {
  if (failed == null || failed <= 0) return null;
  final entries = <String>[];
  final block = _dartFailingBlock.allMatches(output).lastOrNull;
  if (block != null) {
    for (final line in output.substring(block.end).split('\n').skip(1)) {
      final m = _dartFailingEntry.firstMatch(line);
      if (m == null) break;
      entries.add(m[1]!);
    }
  } else {
    entries.addAll([for (final m in _pytestFailingEntry.allMatches(output)) m[1]!]);
  }
  if (entries.length != failed) return null;
  return {for (final e in entries) normalizeTestPath(e)};
}

final _testFile = RegExp(r'[\w./-]*_test\.dart\b');
final _testDir = RegExp(
  r'(?:^|\s)((?:test|integration_test)(?:/[\w.-]+)*/?)(?=$|[\s;&|)])',
);
final _nameFilter = RegExp(r"""--(?:plain-)?name[ =]("[^"]*"|'[^']*'|\S+)""");

/// The test files, test directories and name filters a test command names.
/// With no file and no directory it names the whole suite. Several distinct
/// name filters (a compound command) are kept together, so only an
/// unfiltered run covers them.
Map<String, Object?> testScope(String command, {String? startCwd, String? projectRoot}) {
  final code = _shellCode(command);
  if (code == null) {
    return {
      'files': ['(unproven shell scope)'],
      'dirs': <String>[],
      'name': null,
      'known': false,
    };
  }
  // Analyzer arguments and edited file names are not executed test coverage.
  final runs = RegExp(
    // Leading `NAME=value` assignments (`ATA_OUT=$PWD/x flutter test file`) belong to the runner's statement; without them
    // the run is not found and every file or directory named anywhere in the command would be read as executed coverage.
    r'(?:^|[;\n&])\s*(?:[A-Za-z_]\w*=\S*\s+)*(?:fvm\s+)?(?:\S*/)?(?:dart|flutter)(?:\s+(?:--packages(?:=\S+|\s+\S+)|--enable-experiment=\S+))*\s+(?:test\b|(?:run\s+)?(?=(?:\S*/)?test/\S*_test\.dart\b))([^;\n|]*)',
  ).allMatches(code).toList();
  // A redirection target (`> $LOG 2>&1`) is where the output goes, not something the run covers.
  // Plain `NAME=value` assignments in the same command are resolved, but only when a name has exactly one value; a name
  // assigned twice, or set by command substitution, stays unresolved and keeps the scope unproven. A reporter option
  // names where results are written, never what ran.
  final assigned = <String, Set<String>>{};
  for (final a in RegExp(r'''(?:^|[\s;&(])([A-Za-z_]\w*)=([^\s;&|"'$`()]*)''').allMatches(runs.length == 1 ? code.substring(0, runs.single.end - runs.single[1]!.length) : code)) {
    (assigned[a[1]!] ??= {}).add(a[2]!);
  }
  final known = {
    for (final e in assigned.entries)
      if (e.value.length == 1 && e.value.single.isNotEmpty) e.key: e.value.single,
  };
  String arguments(Match r) => r[1]!
      .split('&&')
      .first
      .replaceAll(RegExp(r'\s(?:\d?>>?|<)(?:&\d+|\s*\S+)'), '')
      .replaceAll(RegExp(r'--(?:file-)?reporter[ =]\S+'), '')
      .replaceAllMapped(RegExp(r'\$\{?([A-Za-z_]\w*)\}?'), (v) => known[v[1]] ?? v[0]!);
  if (runs.length > 1 || runs.any((r) => arguments(r).contains(r'$'))) {
    return {
      'files': ['(unproven shell scope)'],
      'dirs': <String>[],
      'name': null,
      'known': false,
    };
  }
  command = runs.isEmpty ? code : arguments(runs.single);
  final files = _testFile
      .allMatches(command)
      .map((m) => normalizeTestPath(m[0]!))
      .toSet();
  final dirs = <String>{};
  for (final m in _testDir.allMatches(command)) {
    final path = m[1]!;
    if (path.endsWith('.dart')) continue; // A file, not a directory.
    // `flutter test` / `dart test`: the subcommand, not the test/ folder.
    final before = command.substring(0, m.start).trimRight();
    if (path == 'test' && RegExp(r'\b(flutter|dart|run)$').hasMatch(before)) {
      continue;
    }
    dirs.add(path.endsWith('/') ? path : '$path/');
  }
  final names = {for (final m in _nameFilter.allMatches(command)) m[1]!};
  // The directory (package) the run started in. A run in another directory is a different suite even when the paths look alike;
  // an unknown directory is never equal to anything.
  // A run the Bridge parsed carries the directory its own statement started in (a trailing cd does not matter). A runner it does
  // not parse cannot be located in the command, so it takes the directory set by LEADING cd statements only (cd, variable
  // assignments and nothing else before them). Any directory change after another statement could sit before or after the
  // runner: the invocation's directory is then ambiguous and unproven (fail closed).
  // An unknown start directory (tracked from earlier commands) is proven again by an absolute `cd` before the run.
  final cwd = runs.length > 1
      ? null
      : runs.isEmpty
      ? _unparsedRunnerCwd(code, startCwd, projectRoot)
      : shellCwdAfter(code.substring(0, runs.single.start), startCwd, projectRoot: projectRoot, stripped: true);
  // Identity of what ran: each file or directory resolved against the directory the run started in (project-relative, or
  // absolute outside the project), so `test/a_test.dart` run in one package is never the same file as `test/a_test.dart` run in
  // another. Only a proven directory yields identities; an unknown one yields none and the run proves nothing about any file.
  final proven = runs.length <= 1 && cwd != null;
  String? identity(String token) {
    if (token.startsWith('/')) {
      final root = projectRoot?.replaceFirst(RegExp(r'/+$'), '');
      if (root != null && root.isNotEmpty && (token == root || token.startsWith('$root/'))) return _joinNormalized('.', token.substring(root.length));
      return _joinNormalized('/', token);
    }
    return _joinNormalized(cwd!, token);
  }

  final fileIds = proven ? [for (final m in _testFile.allMatches(command)) identity(m[0]!)] : const <String?>[];
  final dirIds = proven ? [for (final d in dirs) identity(d)] : const <String?>[];
  final identified = proven && !fileIds.contains(null) && !dirIds.contains(null);
  return {
    'files': files.toList()..sort(),
    'dirs': dirs.toList()..sort(),
    'name': names.isEmpty ? null : (names.toList()..sort()).join(' | '),
    // Only a run the Bridge could attribute to one directory carries one (a runner it does not parse keeps the earlier comparison).
    if ((startCwd != null || cwd != null) && runs.length <= 1) 'cwd': cwd ?? '(unknown)',
    if (identified) ...{
      'ids': (fileIds.cast<String>().toSet().toList()..sort()),
      'dir_ids': (dirIds.cast<String>().toSet().toList()..sort()),
    },
  };
}

ValidationOutcome _validationOutcome(
  String kind,
  String command,
  String output, {
  required bool? isError,
  bool interrupted = false,
}) {
  if (interrupted) {
    return ValidationOutcome('cancelled', basis: 'command was interrupted');
  }
  if (isError == null) {
    return ValidationOutcome('running', basis: 'no result recorded yet');
  }
  if (isError && RegExp(r'Command timed out').hasMatch(output)) {
    return ValidationOutcome('cancelled', basis: 'command timed out');
  }
  final evidence = switch (kind) {
    'test' => _testEvidence(output, command, isError: isError),
    'analyze' => _analyzerEvidence(output, isError: isError),
    'format' => _formatEvidence(output),
    'build' => _buildEvidence(output),
    _ => null,
  };
  if (evidence != null) return evidence;
  final echoed = echoedExitStatus(kind, command, output);
  if (echoed != null) return echoed;
  if (hasTrustworthyExitStatus(command)) {
    return ValidationOutcome(
      isError ? 'failed' : 'passed',
      basis:
          'exit status of the tool itself (${isError ? 'non-zero' : '0'}); '
          'no summary in the output',
    );
  }
  return isError
      ? ValidationOutcome(
          'command_error',
          basis:
              'the shell command failed, but its output shows no test '
              'result; the failure may come from a wrapper (pipe, grep, '
              'tail) rather than the tests',
        )
      : ValidationOutcome(
          'unknown',
          basis:
              'exit status belongs to a pipeline or compound command and '
              'the output shows no summary',
        );
}

final _bridgeTestSummary = RegExp(
  r'^bridge_test: (\d+) passed, (\d+) failed, (\d+) skipped .*\(runner exit (-?\d+)\)(; the run did not complete)?',
  multiLine: true,
);

final _bridgeTestReport = RegExp(r'report: \S*/test_runs/(\d+)\.json');
final _negativeControl = RegExp(
  r'^bridge_test negative control (confirmed|NOT confirmed): (.*)$',
  multiLine: true,
);
final _standaloneTestPass = RegExp(
  r'^ALL (\d+)\s+[^\r\n]*?\bTESTS?\s+PASSED\b',
  multiLine: true,
  caseSensitive: false,
);
final _standaloneTestFail = RegExp(
  r'^(?:FAIL(?:ED)?\b|ERROR\b|Unhandled exception:)',
  multiLine: true,
);
final _fileSizeGuardPass = RegExp(
  r'^[A-Z0-9_]*FILE_SIZE\s+PASS:\s*0\s+violations\b',
  multiLine: true,
);

ValidationOutcome? _testEvidence(
  String output,
  String command, {
  bool? isError,
}) {
  final report = _changeAwareReport(output);
  if (report != null) return report;
  final json = _flutterJson(output);
  if (json != null) return json;
  // A negative control (`bridge_test expect-fail`): the runner itself
  // asserted that the named tests failed for the stated reason. The Bridge
  // confirms the verdict from the run's own report and manifest.
  final nc = _negativeControl.allMatches(output).lastOrNull;
  if (nc != null) {
    final confirmed = nc[1] == 'confirmed';
    final run = int.tryParse(_bridgeTestReport.firstMatch(nc[0]!)?[1] ?? '');
    return ValidationOutcome(
      confirmed ? 'passed' : 'failed',
      testRun: run,
      negativeControl: {'confirmed': confirmed, 'run': run},
      basis:
          'bridge_test negative control ${confirmed ? 'confirmed' : 'not confirmed'}: ${_short(nc[2]!)}',
    );
  }
  final bt = _bridgeTestSummary.allMatches(output).lastOrNull;
  if (bt != null) {
    final failed = int.parse(bt[2]!);
    final complete = bt[5] == null;
    return ValidationOutcome(
      !complete
          ? 'cancelled'
          : (failed == 0 && bt[4] == '0' ? 'passed' : 'failed'),
      passed: int.parse(bt[1]!),
      failed: failed,
      skipped: int.parse(bt[3]!),
      testRun: int.tryParse(
        _bridgeTestReport.firstMatch(_lineAt(output, bt.start))?[1] ?? '',
      ),
      basis: 'bridge_test summary of the runner\'s JSON report',
    );
  }
  final m = _summaryLine.allMatches(output).lastOrNull;
  ValidationOutcome? tests;
  if (m != null) {
    final failed = int.tryParse(m[3] ?? '') ?? 0;
    tests = ValidationOutcome(
      m[4]!.startsWith('All') && failed == 0 ? 'passed' : 'failed',
      passed: int.parse(m[1]!),
      skipped: int.tryParse(m[2] ?? ''),
      failed: failed,
      basis: 'test runner summary line',
    );
  } else {
    final p = _pytestSummary.allMatches(output).lastOrNull;
    if (p != null) {
      int? count(String word) =>
          int.tryParse(RegExp('(\\d+) $word').firstMatch(p[1]!)?[1] ?? '');
      final failed = (count('failed') ?? 0) + (count('errors?') ?? 0);
      tests = ValidationOutcome(
        failed == 0 ? 'passed' : 'failed',
        passed: count('passed'),
        failed: failed,
        skipped: count('skipped'),
        basis: 'pytest summary line',
      );
    } else if (_standaloneTestPass.hasMatch(output)) {
      final sm = _standaloneTestPass.allMatches(output).last;
      final bad = _standaloneTestFail.hasMatch(output) || isError == true;
      tests = ValidationOutcome(
        bad ? 'failed' : 'passed',
        passed: int.parse(sm[1]!),
        failed: bad ? 1 : 0,
        basis: 'standalone test summary line',
      );
    } else if (RegExp(r'^Ran \d+ tests?', multiLine: true).hasMatch(output)) {
      final ok = RegExp(r'^OK\b', multiLine: true).hasMatch(output);
      final bad = RegExp(r'^FAILED \(', multiLine: true).hasMatch(output);
      if (ok || bad) {
        tests = ValidationOutcome(
          ok ? 'passed' : 'failed',
          basis: 'unittest summary',
        );
      }
    }
  }
  // `dart test; dart analyze` in one command: combine both verdicts.
  final analyzer = RegExp(r'\b(flutter|dart)\s+analyze\b').hasMatch(command)
      ? _analyzerEvidence(output)
      : null;
  if (tests == null) {
    return analyzer == null
        ? null
        : ValidationOutcome(
            analyzer.status == 'failed' ? 'failed' : 'unknown',
            basis: '${analyzer.basis}; no test-run result was recorded',
            issues: analyzer.issues,
            errors: analyzer.errors,
            warnings: analyzer.warnings,
            infos: analyzer.infos,
          );
  }
  if (analyzer == null) return tests;
  final testsFailed = tests.status == 'failed';
  final analyzerFailed = analyzer.status == 'failed';
  return ValidationOutcome(
    testsFailed || analyzerFailed ? 'failed' : 'passed',
    failureFamily: testsFailed && analyzerFailed
        ? 'test_and_analyzer'
        : testsFailed
        ? 'test'
        : analyzerFailed
        ? 'analyzer'
        : null,
    tests: {
      'status': tests.status,
      'passed': ?tests.passed,
      'failed': ?tests.failed,
      'basis': tests.basis,
    },
    passed: tests.passed,
    failed: tests.failed,
    skipped: tests.skipped,
    issues: analyzer.issues,
    errors: analyzer.errors,
    warnings: analyzer.warnings,
    infos: analyzer.infos,
    basis: '${tests.basis}; ${analyzer.basis}',
  );
}

/// `flutter test --reporter json` / `dart test -r json` events.
ValidationOutcome? _flutterJson(String output) {
  var passed = 0, failed = 0, skipped = 0;
  bool? success;
  for (final line in const LineSplitter().convert(output)) {
    if (!line.startsWith('{') || !line.contains('"type"')) continue;
    final Object? j;
    try {
      j = jsonDecode(line);
    } on FormatException {
      continue;
    }
    if (j is! Map) continue;
    if (j['type'] == 'testDone' && j['hidden'] != true) {
      if (j['skipped'] == true) {
        skipped++;
      } else if (j['result'] == 'success') {
        passed++;
      } else {
        failed++;
      }
    } else if (j['type'] == 'done' && j['success'] is bool) {
      success = j['success'] as bool;
    }
  }
  if (success == null) return null;
  return ValidationOutcome(
    success && failed == 0 ? 'passed' : 'failed',
    passed: passed,
    failed: failed,
    skipped: skipped,
    basis: 'machine-readable test results (--reporter json)',
  );
}

ValidationOutcome? _analyzerEvidence(String output, {bool? isError}) {
  int count(String s) =>
      _severityLine.allMatches(output).where((m) => m[1] == s).length;
  if (_fileSizeGuardPass.hasMatch(output) && isError != true) {
    return ValidationOutcome(
      'passed',
      issues: 0,
      basis: 'file-size guard: 0 violations',
    );
  }
  if (output.contains('No issues found!')) {
    return ValidationOutcome(
      'passed',
      issues: 0,
      basis: 'analyzer: no issues found',
    );
  }
  final m = _issuesFound.allMatches(output).lastOrNull;
  if (m == null) return null;
  final errors = count('error'), warnings = count('warning');
  final infos = count('info');
  // Without the issue lines (e.g. output cut by tail) the severity, and so
  // the verdict, is unknown; fall back to the exit-status rules.
  if (errors + warnings + infos == 0) return null;
  return ValidationOutcome(
    // Info-level lints alone do not fail an analysis.
    errors + warnings > 0 ? 'failed' : 'passed',
    issues: int.parse(m[1]!),
    errors: errors,
    warnings: warnings,
    infos: infos,
    basis: 'analyzer: $errors errors, $warnings warnings, $infos infos',
  );
}

ValidationOutcome? _formatEvidence(String output) {
  final m = _formatted.allMatches(output).lastOrNull;
  if (m == null) return null;
  final changed = int.parse(m[2]!);
  return ValidationOutcome(
    changed == 0 ? 'passed' : 'failed',
    issues: changed,
    basis: changed == 0
        ? 'formatter: all ${m[1]} files already formatted'
        : 'formatter: $changed of ${m[1]} files need formatting',
  );
}

ValidationOutcome? _buildEvidence(String output) {
  if (RegExp(r'^✓ Built ', multiLine: true).hasMatch(output) ||
      RegExp(r'^Generated: ', multiLine: true).hasMatch(output)) {
    return ValidationOutcome('passed', basis: 'build output reports success');
  }
  if (RegExp(
    r'BUILD FAILED|Compilation failed|^Error: ',
    multiLine: true,
  ).hasMatch(output)) {
    return ValidationOutcome('failed', basis: 'build output reports errors');
  }
  return null;
}

/// The tool a segment must invoke, per validation kind, for an echoed `$?`
/// to count as that tool's own exit status.
final _echoTools = {
  'test': RegExp(
    r'^(?:time\s+)?(?:(?:flutter|dart)\s+test\b|(?:python3?\s+-m\s+)?pytest\b)',
  ),
  // A project guard (`dart run tool/check_x.dart`) is an analyzer-kind check too (see validationKind).
  'analyze': RegExp(
    r'^(?:time\s+)?(?:(?:flutter|dart)\s+analyze\b|(?:fvm\s+)?dart\s+(?:run\s+)?(?:\S*/)?tool/check_[A-Za-z0-9_]+\.dart\b)',
  ),
  'format': RegExp(r'^(?:time\s+)?dart\s+format\b.*--set-exit-if-changed'),
  'build': RegExp(r'^(?:time\s+)?flutter\s+build\b'),
};
final _redirect = RegExp(r'\s*(?:\d?>>?\s*&?\s*\S+|&>\s*\S+)');

/// Leading `NAME=value` assignments of a statement: they set the tool's environment, the status is still the tool's.
final _leadingAssignments = RegExp(r'''^(?:[A-Za-z_]\w*=(?:"[^"`]*"|'[^']*'|[^\s"'`]*)\s+)+''');
final _echoStatus = RegExp(r'''^echo\s+(["']?)(.*)\$\?(.*?)\1\s*$''');

/// `[NAME=value …] TOOL [> file] [2>&1]; echo "label $?"`: the echoed status is
/// the exit status of TOOL itself, because `$?` refers to the command
/// immediately before it. Accepted only when that command is a plain
/// invocation of the expected tool (no pipe, `||`, substitution or background
/// job; leading environment assignments only set its environment) and its
/// echoed line is accounted for: every output line of that label is one of
/// the command's echoes, matched in order, so no other line can stand in.
ValidationOutcome? echoedExitStatus(
  String kind,
  String command,
  String output,
) {
  final tool = _echoTools[kind];
  if (tool == null) return null;
  final segments = command
      .split(RegExp(r';|\n'))
      .map((x) => x.trim())
      .where((x) => x.isNotEmpty)
      .toList();
  for (var i = 1; i < segments.length; i++) {
    final echo = _echoStatus.firstMatch(segments[i]);
    if (echo == null) continue;
    var prev = segments[i - 1];
    while (_leadingCd.hasMatch(prev)) {
      prev = prev.replaceFirst(_leadingCd, '');
    }
    // `A && TOOL; echo $?`: a 0 proves TOOL ran and succeeded; any other
    // status could be A's, so it proves nothing.
    final chain = prev.split('&&');
    final statement = chain.last.replaceAll(_redirect, '').trim();
    final bare = statement.replaceFirst(_leadingAssignments, '');
    final chained = chain.length > 1;
    if (!tool.hasMatch(bare) ||
        RegExp(r'\||&|`|\$\(|<').hasMatch(statement) ||
        chain.any((c) => c.contains('|') || c.contains('`'))) {
      continue;
    }
    final label = RegExp(
      '^${RegExp.escape(echo[2]!)}(\\d+)${RegExp.escape(echo[3]!)}\\s*\$',
      multiLine: true,
    );
    // Echoes print in order, one line each. With several echoes of the same label the k-th one's line is the k-th
    // matching line, but only when every matching line is an echo's: a line any tool printed itself makes it ambiguous.
    final sameLabel = [
      for (var j = 0; j < segments.length; j++)
        if (_echoStatus.firstMatch(segments[j]) case final m? when m[2] == echo[2] && m[3] == echo[3]) j,
    ];
    final lines = label.allMatches(output).toList();
    if (lines.length != sameLabel.length) continue;
    final line = lines[sameLabel.indexOf(i)];
    final code = int.parse(line[1]!);
    if (chained && code != 0) return null;
    return ValidationOutcome(
      code == 0 ? 'passed' : 'failed',
      basis:
          'exit status $code of `${_short(bare)}`, echoed immediately after '
          'it ran',
    );
  }
  return null;
}

/// The whole line of [output] that starts at [start].
String _lineAt(String output, int start) {
  final end = output.indexOf('\n', start);
  return output.substring(start, end < 0 ? output.length : end);
}

String _short(String s) => s.length <= 80 ? s : '${s.substring(0, 80)}…';

/// A test file path as every runner format names the same file: relative
/// to the project (`./x` and absolute paths reduced to their `test/` or
/// `integration_test/` part). Paths outside those folders stay as written.
String normalizeTestPath(String path) {
  var p = path.trim();
  while (p.startsWith('./')) {
    p = p.substring(2);
  }
  final m = RegExp(r'(?:^|/)((?:integration_)?test/.+)$').firstMatch(p);
  return m == null ? p : m[1]!;
}

/// The JSON report of a change-aware test runner (for example
/// `tool/change_aware_tests.dart run`): `results` per executed test file,
/// the runner's own `completion` proof (exit code and terminal `done`
/// event) and `failed_tests`. Only executed files count; results reused
/// from an earlier run are not in `results`. Null when the output holds no
/// complete report (for example the head was cut by `tail`): such output
/// verifies nothing.
ValidationOutcome? _changeAwareReport(String output) {
  final end = output.lastIndexOf('}');
  if (end < 0) return null;
  Map? report;
  for (
    var i = output.indexOf('{');
    i >= 0 && i < end;
    i = output.indexOf('{', i + 1)
  ) {
    try {
      final j = jsonDecode(output.substring(i, end + 1));
      if (j is Map && j['completion'] is Map && j.containsKey('selected')) {
        report = j;
        break;
      }
    } on FormatException {
      continue;
    }
  }
  if (report == null) return null;
  final completion = report['completion'] as Map;
  final complete = completion['complete'] == true;
  final files = {
    for (final MapEntry(:key, :value)
        in ((report['results'] as Map?) ?? const {}).entries)
      // Exactly as the runner named the file: reducing it to its test/ part would merge two packages' same-named tests.
      '$key': '$value',
  };
  final failedTests = ((report['failed_tests'] as List?) ?? const []).length;
  final failing = files.values.where((r) => r == 'fail').length;
  final passing = files.values.where((r) => r == 'pass').length;
  const basis =
      'change-aware runner report (per-file results and runner completion)';
  if (failing > 0 || failedTests > 0) {
    return ValidationOutcome(
      'failed',
      failed: failedTests > 0 ? failedTests : null,
      files: files,
      basis: basis,
    );
  }
  if (!complete) {
    return ValidationOutcome(
      'cancelled',
      files: files,
      basis:
          '$basis: the run did not complete (${completion['problem'] ?? 'no completion proof'})',
    );
  }
  if (files.isEmpty || passing != files.length) {
    return ValidationOutcome(
      'unknown',
      files: files,
      basis: files.isEmpty
          ? '$basis: no test file was executed'
          : '$basis: not every executed file passed with completion proof',
    );
  }
  return ValidationOutcome('passed', failed: 0, files: files, basis: basis);
}

// Here-document bodies are data; never infer executable scope from their imports.
String? _shellCode(String command) {
  // Source text written by a shell here-document is data, not test scope.
  // In particular package:flutter_test/flutter_test.dart is an import,
  // never a test file executed by the command after the document.
  final lines = <String>[];
  final pending = <({String end, bool tabs})>[];
  final header = RegExp(
    r'''(?<!<)<<(?!<)(-)?\s*(['"]?)([A-Za-z_][A-Za-z_0-9]*)\2''',
  );
  for (final line in command.split('\n')) {
    if (pending.isNotEmpty) {
      final doc = pending.first;
      if ((doc.tabs ? line.replaceFirst(RegExp(r'^\t+'), '') : line) == doc.end) {
        pending.removeAt(0);
      }
      continue;
    }
    lines.add(line);
    for (final m in header.allMatches(line)) {
      pending.add((end: m[3]!, tabs: m[1] != null));
    }
  }
  if (pending.isNotEmpty) return null;
  return lines.join('\n');
}

/// Joins [relative] onto the project-relative [base] ('.' is the project root) and normalizes it, or null when it
/// escapes the project root. The one representation of "the same directory": `cd ../.. && dart analyze test/x` from
/// `test/x` and `dart analyze test/x` from the root name the same resolved path.
String? _joinNormalized(String base, String relative) {
  final absolute = base.startsWith('/');
  final parts = <String>[];
  for (final segment in [...base.split('/'), ...relative.split('/')]) {
    if (segment.isEmpty || segment == '.') continue;
    if (segment == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
    } else {
      parts.add(segment);
    }
  }
  if (absolute) return '/${parts.join('/')}';
  return parts.isEmpty ? '.' : parts.join('/');
}

/// Applies the `cd` statements in [code] to the project-relative [start] ('.' is the project root). Returns the
/// directory they end in, or null when it cannot be known (an absolute path outside [projectRoot], `~`, `cd -`,
/// variables, a subshell or conditional cd, or a path that leaves the project root). Never guesses: an unknown
/// directory is never treated as equal to any other.
String? shellCwdAfter(String command, String? start, {String? projectRoot, bool stripped = false}) {
  final code = stripped ? command : _shellCode(command);
  if (code == null) return null;
  // A cd inside a subshell, group, alternative or conditional does not (reliably) change the shell's directory.
  if (RegExp(r'\(\s*cd\b|\{\s*cd\b|\|\|\s*cd\b|\b(?:if|then|else|while|for|case|do)\b[^\n;]*\bcd\b').hasMatch(code)) {
    return null;
  }
  // An unknown directory (an earlier command's `cd $VAR`) stays unknown through relative moves, but a top-level `cd` to an
  // absolute path names the directory exactly, whatever came before it (2026-11-24: one unresolvable `cd` early in a run
  // had left every later check of that run without a directory, so none could cover an earlier failure).
  String? dir = start;
  for (final m in RegExp(r'(?:^|[;\n&])\s*cd(?:\s+([^;\n&]*))?').allMatches(code)) {
    final target = (m[1] ?? '').trim();
    if (!RegExp(r'^[a-zA-Z0-9_./-]+$').hasMatch(target)) {
      dir = null;
      continue;
    }
    if (target.startsWith('/')) {
      // Under the project root it becomes project-relative; elsewhere the normalized absolute path itself is the
      // directory's one name, so two spellings of it still agree and it never equals a project-relative one.
      final root = projectRoot?.replaceFirst(RegExp(r'/+$'), '');
      final normalized = _joinNormalized('/', target);
      if (normalized == null) return null;
      if (root != null && root.isNotEmpty && (normalized == root || normalized.startsWith('$root/'))) {
        dir = _joinNormalized('.', normalized.substring(root.length)) ?? '.';
      } else {
        dir = normalized;
      }
    } else {
      dir = dir == null ? null : _joinNormalized(dir, target);
    }
  }
  return dir;
}

/// The shell directory the tool itself reported at the end of a Bash result: `Shell cwd was reset to <path>` as the last
/// line, project-relative ('.' is the project root), or null when the result holds no such final line. A path outside the
/// project keeps its normalized absolute name, so it never equals a project-relative one.
String? shellCwdResetTo(String result, {String? projectRoot}) {
  final lines = result.trimRight().split('\n');
  final m = RegExp(r'^Shell cwd was reset to (/\S*)$').firstMatch(lines.last.trim());
  if (m == null) return null;
  final normalized = _joinNormalized('/', m[1]!);
  if (normalized == null) return null;
  final root = projectRoot?.replaceFirst(RegExp(r'/+$'), '');
  if (root != null && root.isNotEmpty && (normalized == root || normalized.startsWith('$root/'))) {
    return _joinNormalized('.', normalized.substring(root.length)) ?? '.';
  }
  return normalized;
}

Map<String, Object?>? analyzerObservation(
  String command,
  String output, {
  bool interrupted = false,
  String? startCwd = '.',
  String? projectRoot,
}) {
  final code = _shellCode(command);
  if (code == null) return null;
  final matches = RegExp(
    r'(?:^|[;\n&])\s*(?:dart|flutter)\s+analyze\b([^;\n|]*)',
  ).allMatches(code).toList();
  if (matches.length != 1) return null;
  final words = matches.single[1]!
      .split('&&')
      .first
      .replaceAll(RegExp(r'2>&1|2>[^ ]+|>[^ ]+'), '')
      .trim()
      .split(RegExp(r'\s+'))
      .where((s) => s.isNotEmpty)
      .toList();
  // The directory the analyzer ran in, resolved from the shell's directory when this command began (tracked across
  // the execution's commands) and every `cd` before it. Paths are then project-relative, so one directory has one
  // name however the command spelled it.
  final prefix = code.substring(0, matches.single.start);
  final cwd = shellCwdAfter(prefix, startCwd, projectRoot: projectRoot, stripped: true);
  var known = cwd != null;
  final paths = <String>[];
  // `NAME=value` assignments before the analyzer resolve `$NAME` in its arguments, only when the name has exactly one plain
  // value; anything else (two values, command substitution, an unset name) leaves the argument unresolved and the paths unknown.
  final assigned = <String, Set<String>>{};
  for (final a in RegExp(r'''(?:^|[\s;&(])([A-Za-z_]\w*)=([^\s;&|"'$`()]*)''').allMatches(prefix)) {
    (assigned[a[1]!] ??= {}).add(a[2]!);
  }
  String resolved(String word) => word.replaceAllMapped(RegExp(r'\$\{?([A-Za-z_]\w*)\}?'), (v) {
    final values = assigned[v[1]];
    return values != null && values.length == 1 && values.single.isNotEmpty ? values.single : v[0]!;
  });
  for (final raw in words) {
    final word = resolved(raw);
    if (const [
      '--fatal-infos',
      '--no-fatal-infos',
      '--fatal-warnings',
      '--no-fatal-warnings',
    ].contains(word)) {
      continue;
    }
    if (!RegExp(r'^[a-zA-Z0-9_./-]+$').hasMatch(word) ||
        word.startsWith('-') ||
        word.startsWith('/')) {
      known = false;
      continue;
    }
    final joined = cwd == null ? null : _joinNormalized(cwd, word);
    if (joined == null) {
      known = false;
      continue;
    }
    paths.add(joined);
  }
  if (cwd != null && paths.isEmpty && known) paths.add(cwd);
  final verdict = interrupted ? null : _analyzerEvidence(output);
  final clean = RegExp(
    r'^No issues found!\s*$',
    multiLine: true,
  ).hasMatch(output);
  final direct =
      RegExp(r'^\s*(?:dart|flutter)\s+analyze\b').hasMatch(code) &&
      !_wrapper.hasMatch(code);
  // The analyzer's own clean verdict line survives `| tail -N`: nothing else
  // prints it, provided the command text does not echo it itself.
  final tailed =
      RegExp(
        r'^\s*\|\s*tail\b[^;\n&|]*(?=$|[;\n&])',
      ).hasMatch(code.substring(matches.single.end)) &&
      !code.contains('No issues found');
  final observed =
      !(clean && _issuesFound.hasMatch(output)) &&
      (verdict?.status == 'failed' ||
          clean &&
              (direct ||
                  tailed ||
                  RegExp(
                    r'^Analyzing [^\n]+',
                    multiLine: true,
                  ).hasMatch(output)));
  final status = observed ? verdict!.status : 'unknown';
  return {
    'family': 'dart_analyze',
    'status': status,
    'paths': paths.isEmpty ? ['.'] : paths,
    'cwd': cwd ?? '(unknown)',
    'resolved': cwd != null,
    'known': known,
    if (status == 'failed' && known && cwd != null && paths.length == 1) ...?_analyzerFailingFiles(output, paths.single),
    // Several targets (2026-11-25): the analyzer prints each issue's path relative to its working directory. Every file it
    // names must lie inside one of the analyzed targets, or the listing proves nothing.
    if (status == 'failed' && known && cwd != null && paths.length > 1) ...?_analyzerFailingFilesOf(output, cwd, paths),
    'basis': observed
        ? verdict!.basis
        : 'No unambiguous analyzer verdict was retained',
  };
}

final _analyzerIssueLine = RegExp(r'^\s*(?:error|warning|info) - (\S+?):\d+:\d+ - ', multiLine: true);

/// The files the analyzer's own issue lines name, resolved against the one [target] it analyzed (it prints them relative
/// to the analyzed directory, or to a single file's own directory). Only a complete listing counts: as many issue lines
/// as the analyzer's "N issues found" summary, so a clipped tail never narrows what failed. Null otherwise.
Map<String, Object?>? _analyzerFailingFiles(String output, String target) {
  final total = _issuesFound.allMatches(output).lastOrNull;
  final lines = [for (final m in _analyzerIssueLine.allMatches(output)) m[1]!];
  if (total == null || lines.isEmpty || lines.length != int.parse(total[1]!)) return null;
  final base = target.endsWith('.dart') ? (target.contains('/') ? target.substring(0, target.lastIndexOf('/')) : '.') : target;
  final files = <String>{};
  for (final rel in lines) {
    if (rel.startsWith('/')) return null;
    final joined = _joinNormalized(base, rel);
    if (joined == null) return null;
    files.add(joined);
  }
  return {'failing_files': files.toList()..sort()};
}

/// [_analyzerFailingFiles] for an analyzer run given several targets: issue paths are relative to [cwd] (the project-relative
/// working directory). Only a complete listing counts, and every named file must lie inside one of [targets]; otherwise null.
Map<String, Object?>? _analyzerFailingFilesOf(String output, String cwd, List<String> targets) {
  final total = _issuesFound.allMatches(output).lastOrNull;
  final lines = [for (final m in _analyzerIssueLine.allMatches(output)) m[1]!];
  if (total == null || lines.isEmpty || lines.length != int.parse(total[1]!)) return null;
  final files = <String>{};
  for (final rel in lines) {
    if (rel.startsWith('/')) return null;
    final joined = _joinNormalized(cwd, rel);
    if (joined == null || !targets.any((t) => t == '.' || joined == t || joined.startsWith('$t/'))) return null;
    files.add(joined);
  }
  return {'failing_files': files.toList()..sort()};
}

/// Whether the later analyzer run [pass] covers the analyzer failure [failure]: a clean run of the same family in the same
/// directory whose analyzed paths include every path the failing run analyzed, or (2026-11-24) every file the failing run's
/// own complete issue listing named. The second form covers a failure that analyzed more than the later pass did: the files
/// that failed are what must be shown clean; the rest had no issue.
bool analyzerCovers(Map failure, Map pass) {
  if (_analyzerScopeCovers(failure, pass)) return true;
  final failing = failure['failing_files'];
  if (failing is! List || failing.isEmpty) return false;
  return _analyzerScopeCovers({...failure, 'paths': failing}, pass);
}

bool _analyzerScopeCovers(Map failure, Map pass) {
  if (failure['family'] != pass['family'] ||
      failure['known'] != true ||
      pass['known'] != true ||
      // Resolved paths are project-relative, so the spelling of the directory no longer matters; an older record
      // without a resolved directory still needs the same literal one.
      (!(failure['resolved'] == true && pass['resolved'] == true) &&
          failure['cwd'] != pass['cwd']) ||
      pass['status'] != 'passed') {
    return false;
  }
  final paths = (pass['paths'] as List).cast<String>();
  return (failure['paths'] as List).cast<String>().every(
    (p) => paths.any(
      (scope) => scope == '.' || p == scope || p.startsWith('$scope/'),
    ),
  );
}

/// The command as a person would name the check: the shell code with any
/// here-document bodies (written source files) removed, so a title starts
/// with the tool that ran, not the file it wrote. A stored command that was
/// clipped inside a here-document falls back to its first line.
String executableCommand(String command) {
  final code = _shellCode(command);
  if (code != null) {
    // A line that only writes a file from a here-document names no check.
    final rest = code
        .split('\n')
        .where((l) => !RegExp(r'^\s*cat\s*>>?\s*\S+\s*<<').hasMatch(l))
        .join('\n')
        .trim();
    return rest.isEmpty ? code.trim() : rest;
  }
  return command
      .split('\n')
      .first
      .replaceAll(RegExp(r'<<-?\s*[\x27"]?\w+[\x27"]?.*$'), '')
      .trim();
}

/// A test path resolved against the directory a run started in: project-relative, or absolute outside the project. Absolute paths
/// inside the project reduce to the project form. Null when the path escapes what can be named.
String? scopeIdentity(String token, String cwd, String? projectRoot) {
  if (token.startsWith('/')) {
    final root = projectRoot?.replaceFirst(RegExp(r'/+$'), '');
    if (root != null && root.isNotEmpty && (token == root || token.startsWith('$root/'))) return _joinNormalized('.', token.substring(root.length));
    return _joinNormalized('/', token);
  }
  return _joinNormalized(cwd, token);
}

/// The start directory of a runner the Bridge cannot locate in [code]: the directory after the LEADING `cd` statements, or null when
/// a directory change follows any other statement (before or after the runner: not decidable). Variable assignments may lead too.
String? _unparsedRunnerCwd(String code, String? startCwd, String? projectRoot) {
  final statements = [for (final s in code.split(RegExp(r'[;\n]|&&|\|\|')).map((s) => s.trim()).where((s) => s.isNotEmpty)) s];
  final leading = <String>[];
  var other = false;
  for (final s in statements) {
    final plain = s.replaceFirst(RegExp(r'^(?:[({]\s*|then\b\s*|do\b\s*)+'), '');
    final moves = RegExp(r'^(?:cd|pushd|popd)\b').hasMatch(plain);
    final assigns = RegExp(r'^[A-Za-z_]\w*=\S*$').hasMatch(plain);
    if (moves) {
      if (other || plain != s) return null; // a directory change after another statement, or inside a group or branch
      leading.add(s);
    } else if (!assigns) {
      other = true;
    }
  }
  if (leading.isEmpty) return startCwd;
  return shellCwdAfter(leading.join('; '), startCwd, projectRoot: projectRoot);
}
