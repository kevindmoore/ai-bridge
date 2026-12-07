import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/execution/scratch_clean.dart';
import 'package:ai_bridge/src/projects/git.dart';
import 'package:ai_bridge/src/testing/test_impact.dart';
import 'package:ai_bridge/src/testing/test_ledger.dart';

const _usage = '''
bridge_test: change-aware testing for Claude Code runs started by the bridge.

  bridge_test plan [--all] [--changed a,b] [--json]
      Which tests this execution's changes can affect (--all: every test,
      for a milestone suite), which earlier verified passes can be reused
      (byte-identical inputs), and the targeted analyze/format commands.
  bridge_test run <test files...> | --plan | --full
      Runs tests with a JSON report kept by the bridge and prints a compact
      summary. --plan runs the tests the latest plan marked RUN.
  bridge_test expect-fail <test file> --name <test name> --reason <text>
      A negative control: runs the named test(s) of one file and confirms
      that every one of them FAILS and that each failure's message contains
      <text>. Each test must declare itself in its own name ("negative
      control"). It exits 0 only then; a test that passes, fails for another
      reason or does not run makes it exit 1. Use it for a deliberate
      regression reproduction or a mutation check, instead of reporting an
      ordinary failing run as intentional: the Bridge treats a failure as
      expected only on this runner's confirmation.
  bridge_test scratch-clean <paths...>
      Deletes files and folders strictly inside this run's own scratch
      folder (its TMPDIR). Anything else is refused and left untouched;
      plain rm -rf stays denied. Exits 1 if any path was refused.

Run it from the project root. Inside a bridge execution it reads
CLAUDE_BRIDGE_EXECUTION_ID / CLAUDE_BRIDGE_STATE_DIR / CLAUDE_BRIDGE_PROJECT_ID.
''';

Future<void> main(List<String> argv) async {
  if (argv.isEmpty || argv.first == '--help') {
    stdout.write(_usage);
    exit(argv.isEmpty ? 64 : 0);
  }
  final ctx = _Context.fromEnvironment();
  switch (argv.first) {
    case 'plan':
      exit(await _plan(ctx, argv.skip(1).toList()));
    case 'run':
      exit(await _run(ctx, argv.skip(1).toList()));
    case 'expect-fail':
      exit(await _expectFail(ctx, argv.skip(1).toList()));
    case 'scratch-clean':
      exit(_scratchClean(ctx, argv.skip(1).toList()));
  }
  stderr.write(_usage);
  exit(64);
}

int _scratchClean(_Context ctx, List<String> paths) {
  if (!ctx.inExecution) {
    stderr.writeln('bridge_test scratch-clean works only inside a Bridge execution; nothing was deleted.');
    return 64;
  }
  final found = activeScratch(ctx.stateDir!, ctx.executionId!);
  if (found.scratch == null) {
    stderr.writeln('bridge_test scratch-clean: ${found.problem}; nothing was deleted.');
    return 1;
  }
  if (paths.isEmpty) {
    stderr.writeln('Name the files or folders inside ${found.scratch} to delete.');
    return 64;
  }
  final r = cleanScratch(paths, scratch: found.scratch!);
  for (final d in r.deleted) {
    stdout.writeln('deleted $d');
  }
  r.refused.forEach((p, why) => stdout.writeln('refused $p: $why'));
  stdout.writeln('bridge_test scratch-clean: ${r.deleted.length} deleted, ${r.refused.length} refused');
  return r.ok ? 0 : 1;
}

class _Context {
  _Context(this.root, this.executionId, this.stateDir, this.projectId);

  final String root;
  final String? executionId;
  final String? stateDir;
  final String? projectId;

  static _Context fromEnvironment() {
    final env = Platform.environment;
    final top = Process.runSync('git', ['rev-parse', '--show-toplevel']);
    final root = top.exitCode == 0
        ? (top.stdout as String).trim()
        : Directory.current.path;
    return _Context(
      Directory(root).resolveSymbolicLinksSync(),
      env['CLAUDE_BRIDGE_EXECUTION_ID'],
      env['CLAUDE_BRIDGE_STATE_DIR'],
      env['CLAUDE_BRIDGE_PROJECT_ID'],
    );
  }

  bool get inExecution =>
      executionId != null && stateDir != null && projectId != null;

  String? get executionDir =>
      inExecution ? '$stateDir/executions/$executionId' : null;

  TestImpact impact() => TestImpact(
    root,
    extraInputs: [
      for (final l
          in (Platform.environment['CLAUDE_BRIDGE_TEST_INPUTS'] ?? '').split(
            ':',
          ))
        if (l.isNotEmpty) l,
    ],
  );

  Map<String, Map<String, Object?>> ledger() => inExecution
      ? TestLedger(ledgerPath(stateDir!, projectId!)).read()
      : const {};

  /// Files this execution changed: launch snapshot versus now (the bridge's
  /// own snapshots, so older uncommitted work is excluded).
  Future<List<String>> changedFiles() async {
    if (inExecution) {
      final meta = File('$executionDir/meta.json');
      final before = meta.existsSync()
          ? (jsonDecode(meta.readAsStringSync()) as Map)['before_tree']
                as String?
          : null;
      if (before != null) {
        final git = Git(
          root,
          snapshotObjectDir: '$stateDir/objects/$projectId',
        );
        final now = await git.snapshotTree();
        if (now != null) {
          final out = await git.diffTrees(before, now, [
            '--name-only',
            '--no-renames',
          ]);
          return out.split('\n').where((l) => l.isNotEmpty).toList();
        }
      }
    }
    final tracked = Process.runSync('git', ['diff', '--name-only', 'HEAD']);
    final untracked = Process.runSync('git', [
      'ls-files',
      '--others',
      '--exclude-standard',
    ]);
    return [
      ...'${tracked.stdout}'.split('\n'),
      ...'${untracked.stdout}'.split('\n'),
    ].where((l) => l.isNotEmpty).toSet().toList();
  }
}

Future<int> _plan(_Context ctx, List<String> args) async {
  final impact = ctx.impact();
  final changedArg = _option(args, 'changed');
  final changed = changedArg != null
      ? changedArg.split(',').where((x) => x.isNotEmpty).toList()
      : await ctx.changedFiles();
  final hit = impact.affected(changed);
  final all = args.contains('--all');
  final candidates = all ? impact.testFiles().toSet() : hit.tests;
  final ledger = ctx.ledger();
  final tests = <Map<String, Object?>>[];
  for (final t in candidates.toList()..sort()) {
    if (!File('${ctx.root}/$t').existsSync()) {
      continue; // Deleted test file.
    }
    final hash = impact.inputsHash(t);
    final entry = ledger[t];
    final dynamicInputs = impact.hasDynamicInputs(t);
    final String decision, reason;
    if (dynamicInputs) {
      decision = 'run';
      reason = 'reads files through computed paths, so reuse is never safe';
    } else if (entry == null) {
      decision = 'run';
      reason = 'no verified result recorded by the bridge yet';
    } else if (entry['inputs_hash'] != hash) {
      decision = 'run';
      reason =
          'inputs changed since the verified ${entry['result']} in ${entry['execution_id']}';
    } else if (entry['result'] != 'passed') {
      decision = 'run';
      reason = 'last verified result for these inputs was a failure';
    } else {
      decision = 'reuse';
      reason =
          'verified pass in ${entry['execution_id']} at ${entry['at']} for '
          'byte-identical inputs';
    }
    tests.add({
      'file': t,
      'decision': decision,
      'reason': reason,
      'inputs_hash': hash,
      if (decision == 'reuse') 'verified_in': entry!['execution_id'],
    });
  }
  final dart = [
    for (final c in changed)
      if (c.endsWith('.dart') && File('${ctx.root}/$c').existsSync()) c,
  ];
  final plan = {
    'created_at': DateTime.now().toUtc().toIso8601String(),
    'execution_id': ctx.executionId,
    'changed_files': changed,
    'tests': tests,
    'scope': all ? 'all tests' : 'affected tests',
    'impact_unknown': hit.unknown,
    'full_suite_recommended': !all && hit.unknown.isNotEmpty,
    'runner': impact.usesFlutter ? 'flutter test' : 'dart test',
  };
  if (ctx.executionDir != null) {
    final dir = Directory(testPlansDir(ctx.executionDir!))
      ..createSync(recursive: true);
    final n = dir.listSync().length + 1;
    File('${dir.path}/$n.json').writeAsStringSync(jsonEncode(plan));
  }
  if (args.contains('--json')) {
    stdout.writeln(const JsonEncoder.withIndent(' ').convert(plan));
    return 0;
  }
  final run = tests.where((t) => t['decision'] == 'run').toList();
  final reuse = tests.where((t) => t['decision'] == 'reuse').toList();
  stdout
    ..writeln(
      'bridge_test plan${ctx.inExecution ? ' (execution ${ctx.executionId})' : ' (outside a bridge execution: changes vs HEAD)'}',
    )
    ..writeln(
      'Changed files: ${changed.length}; ${all ? 'all' : 'affected'} tests: '
      '${tests.length} (${run.length} to run, ${reuse.length} reusable)',
    );
  for (final t in tests) {
    stdout.writeln(
      '  ${t['decision'] == 'run' ? 'RUN  ' : 'REUSE'} ${t['file']} — ${t['reason']}',
    );
  }
  if (hit.unknown.isNotEmpty && !all) {
    stdout.writeln(
      'Impact cannot be traced for: ${hit.unknown.take(10).join(', ')}'
      '${hit.unknown.length > 10 ? ' …' : ''}. Plan the whole suite '
      '(bridge_test plan --all, then run --plan) at the end of this milestone.',
    );
  }
  if (dart.isNotEmpty) {
    final files = dart.join(' ');
    stdout
      ..writeln('Targeted checks (changed Dart files only):')
      ..writeln('  ${impact.usesFlutter ? 'flutter' : 'dart'} analyze $files')
      ..writeln('  dart format --output=none --set-exit-if-changed $files');
  }
  if (run.isNotEmpty) stdout.writeln('Next: bridge_test run --plan');
  stdout.writeln(
    'Reused results are earlier verified passes for byte-identical inputs; '
    'report them as reused, never as run in this task.',
  );
  return 0;
}

Future<int> _run(_Context ctx, List<String> args) async {
  final impact = ctx.impact();
  List<String> files;
  final full = args.contains('--full');
  if (full) {
    files = impact.testFiles();
  } else if (args.contains('--plan')) {
    files = _latestPlanRunSet(ctx);
    if (files.isEmpty) {
      stdout.writeln('bridge_test: the latest plan has no tests to run.');
      return 0;
    }
  } else {
    files = [
      for (final a in args)
        if (!a.startsWith('--')) a.replaceFirst(RegExp(r'^\./'), ''),
    ];
    if (files.isEmpty) {
      stderr.writeln('bridge_test run: name test files, --plan or --full.');
      return 64;
    }
  }
  final dir = ctx.executionDir == null
      ? Directory.systemTemp.createTempSync('bridge_test_')
      : (Directory(testRunsDir(ctx.executionDir!))
          ..createSync(recursive: true));
  final n =
      dir.listSync().where((f) => f.path.endsWith('.manifest.json')).length + 1;
  final report = '${dir.path}/$n.json';
  // A fresh analysis per snapshot, so the "after" hashes see current files.
  Map<String, String> hashes() {
    final now = TestImpact(ctx.root, extraInputs: impact.extraInputs);
    return {for (final f in files) f: now.inputsHash(f)};
  }

  final before = hashes();
  final exe = impact.usesFlutter ? 'flutter' : 'dart';
  final cmd = ['test', '--reporter', 'json', if (!full) ...files];
  final started = DateTime.now().toUtc();
  stdout.writeln(
    'bridge_test run $n: $exe ${full ? 'test (full suite)' : 'test ${files.length} file(s)'}',
  );
  final out = File(report).openWrite();
  final p = await Process.start(exe, cmd, workingDirectory: ctx.root);
  final err = StringBuffer();
  await Future.wait([
    out.addStream(p.stdout),
    p.stderr.transform(utf8.decoder).forEach(err.write),
  ]);
  final code = await p.exitCode;
  await out.close();
  final finished = DateTime.now().toUtc();
  final after = hashes();
  final results = TestLedger.parseReport(File(report), ctx.root);
  File('${dir.path}/$n.manifest.json').writeAsStringSync(
    jsonEncode({
      'run': n,
      'execution_id': ctx.executionId,
      // The directory every path in this run's report is relative to (git top level, symlinks resolved).
      'root': ctx.root,
      'full': full,
      'requested': files.length,
      'command': [exe, ...cmd.take(3), if (!full) '<${files.length} files>'],
      'started_at': started.toIso8601String(),
      'finished_at': finished.toIso8601String(),
      'exit_code': code,
      'inputs_before': before,
      'inputs_after': after,
    }),
  );
  var passed = 0, failed = 0, skipped = 0;
  final failing = <String>[];
  for (final MapEntry(key: f, value: r) in results.entries) {
    passed += r['passed'] as int;
    failed += r['failed'] as int;
    skipped += r['skipped'] as int;
    for (final name in (r['failing'] as List)) {
      failing.add('$f: $name');
    }
  }
  final complete = results.values.every((r) => r['complete'] == true);
  final changed = [
    for (final f in files)
      if (before[f] != after[f]) f,
  ];
  stdout.writeln(
    'bridge_test: $passed passed, $failed failed, $skipped skipped in '
    '${finished.difference(started).inSeconds}s (runner exit $code)'
    '${complete ? '' : '; the run did not complete'} — report: $report',
  );
  if (failing.isNotEmpty) {
    stdout.writeln('Failing tests:');
    for (final f in failing.take(30)) {
      stdout.writeln('  - $f');
    }
    if (failing.length > 30) stdout.writeln('  … ${failing.length - 30} more');
  }
  if (results.isEmpty && err.isNotEmpty) {
    final e = err.toString();
    stdout.writeln(e.length > 3000 ? e.substring(e.length - 3000) : e);
  }
  if (changed.isNotEmpty) {
    stdout.writeln(
      'Note: inputs of ${changed.length} test file(s) changed while the '
      'tests ran; their results will not be reused later.',
    );
  }
  return code;
}

/// `bridge_test expect-fail`: see the usage. The run is kept like any
/// other (report and manifest in the execution's `test_runs/`), with the
/// verdict in the manifest's `negative_control`, which the Bridge reads.
Future<int> _expectFail(_Context ctx, List<String> args) async {
  final name = _option(args, 'name');
  final reason = _option(args, 'reason');
  final positional = <String>[];
  for (var i = 0; i < args.length; i++) {
    if (args[i].startsWith('--')) {
      if (!args[i].contains('=')) i++; // Skip the option's value.
      continue;
    }
    positional.add(args[i].replaceFirst(RegExp(r'^\./'), ''));
  }
  if (positional.length != 1 ||
      name == null ||
      name.trim().isEmpty ||
      reason == null ||
      reason.trim().length < 3) {
    stderr.writeln(
      'bridge_test expect-fail: name one test file, --name <test name> and '
      '--reason <text the failure message must contain>.',
    );
    return 64;
  }
  final file = positional.single;
  if (!File('${ctx.root}/$file').existsSync()) {
    stderr.writeln('bridge_test expect-fail: $file does not exist.');
    return 64;
  }
  final impact = ctx.impact();
  final dir = ctx.executionDir == null
      ? Directory.systemTemp.createTempSync('bridge_test_')
      : (Directory(testRunsDir(ctx.executionDir!))
          ..createSync(recursive: true));
  final n =
      dir.listSync().where((f) => f.path.endsWith('.manifest.json')).length + 1;
  final report = '${dir.path}/$n.json';
  String hash() =>
      TestImpact(ctx.root, extraInputs: impact.extraInputs).inputsHash(file);
  final before = hash();
  final exe = impact.usesFlutter ? 'flutter' : 'dart';
  final cmd = ['test', '--reporter', 'json', '--plain-name', name, file];
  final started = DateTime.now().toUtc();
  stdout.writeln('bridge_test run $n: negative control $exe test $file');
  final out = File(report).openWrite();
  final p = await Process.start(exe, cmd, workingDirectory: ctx.root);
  final err = StringBuffer();
  await Future.wait([
    out.addStream(p.stdout),
    p.stderr.transform(utf8.decoder).forEach(err.write),
  ]);
  final code = await p.exitCode;
  await out.close();
  final finished = DateTime.now().toUtc();
  final after = hash();
  final v = negativeControlVerdict(File(report), name: name, reason: reason);
  final problems = [
    ...v.problems,
    if (before != after) 'the test\'s inputs changed while it ran',
  ];
  final confirmed = problems.isEmpty;
  File('${dir.path}/$n.manifest.json').writeAsStringSync(
    jsonEncode({
      'run': n,
      'execution_id': ctx.executionId,
      // The directory every path in this run's report is relative to (git top level, symlinks resolved).
      'root': ctx.root,
      'full': false,
      'requested': 1,
      'command': [exe, ...cmd.take(3), '--plain-name', '<name>', file],
      'started_at': started.toIso8601String(),
      'finished_at': finished.toIso8601String(),
      'exit_code': code,
      'inputs_before': {file: before},
      'inputs_after': {file: after},
      'negative_control': {
        'file': file,
        'name': name,
        'reason': reason,
        'confirmed': confirmed,
        'tests': v.failedAsExpected,
        'problems': problems,
      },
    }),
  );
  stdout.writeln(
    confirmed
        ? 'bridge_test negative control confirmed: '
              '${v.failedAsExpected.length} test(s) of $file failed with '
              '"$reason" — report: $report'
        : 'bridge_test negative control NOT confirmed: ${problems.join('; ')} '
              '— report: $report',
  );
  if (v.ran == 0 && err.isNotEmpty) {
    final e = err.toString();
    stdout.writeln(e.length > 3000 ? e.substring(e.length - 3000) : e);
  }
  return confirmed ? 0 : 1;
}

List<String> _latestPlanRunSet(_Context ctx) {
  if (ctx.executionDir == null) return const [];
  final dir = Directory(testPlansDir(ctx.executionDir!));
  if (!dir.existsSync()) return const [];
  final plans = dir.listSync().whereType<File>().toList()
    ..sort(
      (a, b) => int.parse(
        a.uri.pathSegments.last.split('.').first,
      ).compareTo(int.parse(b.uri.pathSegments.last.split('.').first)),
    );
  if (plans.isEmpty) return const [];
  final plan = jsonDecode(plans.last.readAsStringSync()) as Map;
  return [
    for (final t in (plan['tests'] as List).cast<Map>())
      if (t['decision'] == 'run') '${t['file']}',
  ];
}

String? _option(List<String> args, String name) {
  for (var i = 0; i < args.length; i++) {
    if (args[i] == '--$name' && i + 1 < args.length) return args[i + 1];
    if (args[i].startsWith('--$name=')) {
      return args[i].substring(name.length + 3);
    }
  }
  return null;
}
