import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/claude/command.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:ai_bridge/src/projects/git.dart';
import 'package:ai_bridge/src/testing/test_impact.dart';
import 'package:ai_bridge/src/testing/test_ledger.dart';
import 'package:test/test.dart';

/// Change-aware testing on an isolated demo package: which tests a change
/// affects, fingerprints, the bridge_test runner with a real `dart test`,
/// the bridge-written reuse ledger and verification of reuse claims.
void main() {
  late Directory tmp;
  late String root;
  late String state;
  final bridge = Directory.current.path;

  void write(String rel, String text) {
    File('$root/$rel')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync(text);
  }

  void git(List<String> args) {
    final r = Process.runSync('git', [
      '-c',
      'user.email=t@example.com',
      '-c',
      'user.name=T',
      ...args,
    ], workingDirectory: root);
    if (r.exitCode != 0) throw StateError('git $args: ${r.stderr}');
  }

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('bridge-ca-');
    root = '${tmp.resolveSymbolicLinksSync()}/demo';
    state = '${tmp.resolveSymbolicLinksSync()}/state';
    write(
      'pubspec.yaml',
      'name: demo_pkg\nenvironment:\n  sdk: ^3.5.0\ndev_dependencies:\n  test: any\n',
    );
    write('lib/calc.dart', 'int add(int a, int b) => a + b;\n');
    write('lib/other.dart', "export 'src/helper.dart';\n");
    write('lib/src/helper.dart', 'String greet() => "hi";\n');
    write('lib/unused.dart', 'const unused = 1;\n');
    write('test/fixtures/cases.json', '[1, 2]\n');
    write(
      'test/calc_test.dart',
      "import 'dart:io';\nimport 'package:demo_pkg/calc.dart';\nimport 'package:test/test.dart';\n"
          "void main() {\n  test('adds', () => expect(add(1, 2), 3));\n"
          "  test('reads fixture', () => expect(File('test/fixtures/cases.json').existsSync(), true));\n}\n",
    );
    write(
      'test/other_test.dart',
      "import 'package:demo_pkg/other.dart';\nimport 'package:test/test.dart';\n"
          "void main() => test('greets', () => expect(greet(), 'hi'));\n",
    );
    write(
      'test/dynamic_test.dart',
      "import 'dart:io';\nimport 'package:test/test.dart';\n"
          "void main() { final d = 'test'; test('dyn', () => expect(File('\$d/fixtures/cases.json').existsSync(), true)); }\n",
    );
    write('.gitignore', '.dart_tool/\n');
    final get = Process.runSync('dart', [
      'pub',
      'get',
      '--offline',
    ], workingDirectory: root);
    if (get.exitCode != 0) throw StateError('pub get: ${get.stderr}');
    git(['init', '-q', '-b', 'main']);
    git(['add', '.']);
    git(['commit', '-qm', 'init']);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('impact analysis', () {
    test('maps changes to the tests that can see them', () {
      final i = TestImpact(root);
      expect(i.packageName, 'demo_pkg');
      expect(
        i.closure('test/other_test.dart'),
        contains('lib/src/helper.dart'),
      );
      expect(
        i.dataInputs('test/calc_test.dart'),
        contains('test/fixtures/cases.json'),
      );
      expect(i.affected(['lib/calc.dart']).tests, {'test/calc_test.dart'});
      expect(i.affected(['lib/src/helper.dart']).tests, {
        'test/other_test.dart',
      });
      // dynamic_test names the bare 'test' directory, so it depends on all
      // of it (its computed path reads a fixture).
      expect(i.affected(['test/fixtures/cases.json']).tests, {
        'test/calc_test.dart',
        'test/dynamic_test.dart',
      });
      // Nothing imports it, so no test can be affected.
      final unused = i.affected(['lib/unused.dart']);
      expect(unused.tests, isEmpty);
      expect(unused.unknown, isEmpty);
      // Config changes cannot be narrowed: run everything.
      expect(i.affected(['pubspec.lock']).unknown, ['pubspec.lock']);
      expect(i.affected(['assets/logo.png']).unknown, ['assets/logo.png']);
      expect(i.affected(['README.md']).unknown, isEmpty);
    });

    test('fingerprints follow imports, named data and config', () {
      String hash(String t) => TestImpact(root).inputsHash(t);
      final calc = hash('test/calc_test.dart');
      final other = hash('test/other_test.dart');
      write('lib/src/helper.dart', 'String greet() => "hi"; // edited\n');
      expect(hash('test/calc_test.dart'), calc);
      expect(hash('test/other_test.dart'), isNot(other));
      write('test/fixtures/cases.json', '[1, 2, 3]\n');
      expect(hash('test/calc_test.dart'), isNot(calc));
      final now = hash('test/other_test.dart');
      write('analysis_options.yaml', 'linter:\n');
      expect(hash('test/other_test.dart'), isNot(now));
    });

    test(
      'a test that scans a whole top-level directory depends on all of it',
      () {
        write(
          'test/guard_test.dart',
          "import 'dart:io';\nimport 'package:test/test.dart';\n"
              "void main() => test('scan', () => expect(Directory('lib').existsSync(), true));\n",
        );
        final i = TestImpact(root);
        expect(i.dataInputs('test/guard_test.dart'), contains('lib'));
        expect(i.affected(['lib/unused.dart']).tests, {'test/guard_test.dart'});
        final before = TestImpact(root).inputsHash('test/guard_test.dart');
        write('lib/unused.dart', 'const unused = 22;\n');
        expect(
          TestImpact(root).inputsHash('test/guard_test.dart'),
          isNot(before),
        );
      },
    );

    test(
      'computed file paths make reuse unsafe unless inputs are declared',
      () {
        expect(
          TestImpact(root).hasDynamicInputs('test/dynamic_test.dart'),
          true,
        );
        expect(TestImpact(root).hasDynamicInputs('test/calc_test.dart'), false);
        expect(
          TestImpact(
            root,
            extraInputs: ['test/fixtures'],
          ).hasDynamicInputs('test/dynamic_test.dart'),
          false,
        );
      },
    );
  });

  test(
    'bridge_test plans, runs, records and reuses only verified passes',
    () async {
      // An execution as the bridge would start it: launch snapshot recorded.
      Future<String> startExecution(String id) async {
        final gitApi = Git(root, snapshotObjectDir: '$state/objects/demo');
        final before = await gitApi.snapshotTree();
        Directory('$state/executions/$id').createSync(recursive: true);
        File(
          '$state/executions/$id/meta.json',
        ).writeAsStringSync(jsonEncode({'before_tree': before}));
        return '$state/executions/$id';
      }

      Future<ProcessResult> tool(String id, List<String> args) => Process.run(
        'dart',
        [
          'run',
          '--packages=$bridge/.dart_tool/package_config.json',
          '$bridge/bin/bridge_test.dart',
          ...args,
        ],
        workingDirectory: root,
        environment: {
          'CLAUDE_BRIDGE_EXECUTION_ID': id,
          'CLAUDE_BRIDGE_STATE_DIR': state,
          'CLAUDE_BRIDGE_PROJECT_ID': 'demo',
        },
      );

      final ledger = TestLedger(ledgerPath(state, 'demo'));
      final dir1 = await startExecution('exec_1');
      write('lib/calc.dart', 'int add(int a, int b) => b + a;\n');
      final plan = await tool('exec_1', ['plan']);
      expect(plan.exitCode, 0, reason: '${plan.stderr}');
      expect(
        plan.stdout,
        contains('RUN   test/calc_test.dart — no verified result'),
      );
      expect(plan.stdout, isNot(contains('other_test')));
      expect(plan.stdout, contains('dart analyze lib/calc.dart'));

      final run = await tool('exec_1', ['run', '--plan']);
      expect(run.exitCode, 0, reason: '${run.stdout}${run.stderr}');
      expect(
        run.stdout,
        contains('bridge_test: 2 passed, 0 failed, 0 skipped'),
      );
      // The monitor verifies the run from that summary (not a bare exit 0).
      final outcome = validationOutcome(
        'test',
        '/x/build/bridge_test run --plan',
        '${run.stdout}',
        isError: false,
      );
      expect(outcome.status, 'passed');
      expect(outcome.passed, 2);

      // Only the bridge writes the ledger, after the execution finished.
      expect(ledger.read(), isEmpty);
      final runs = ledger.ingest(
        executionId: 'exec_1',
        executionDir: dir1,
        impact: TestImpact(root),
      );
      expect(runs.single['exit_code'], 0);
      expect(ledger.read()['test/calc_test.dart']!['result'], 'passed');

      // Next execution: calc is unchanged since its verified pass -> reuse.
      final dir2 = await startExecution('exec_2');
      write('lib/src/helper.dart', 'String greet() => "hi";\n// touched\n');
      final plan2 = await tool('exec_2', [
        'plan',
        '--changed',
        'lib/calc.dart,lib/src/helper.dart',
      ]);
      expect(
        plan2.stdout,
        contains('REUSE test/calc_test.dart — verified pass in exec_1'),
      );
      expect(plan2.stdout, contains('RUN   test/other_test.dart'));
      expect(plan2.stdout, contains('report them as reused'));
      var verified = TestLedger.verifyReuse(
        executionDir: dir2,
        ledger: ledger.read(),
        impact: TestImpact(root),
        ranFresh: const {},
      );
      expect(verified.single['status'], 'reused_verified');
      expect(verified.single['verified_in'], 'exec_1');

      // If the inputs change after the plan, the reuse claim is rejected.
      write('lib/calc.dart', 'int add(int a, int b) => a + b + 0;\n');
      verified = TestLedger.verifyReuse(
        executionDir: dir2,
        ledger: ledger.read(),
        impact: TestImpact(root),
        ranFresh: const {},
      );
      expect(verified.single['status'], 'reuse_invalid');

      // A failing run is reported as failed and never offered for reuse.
      write('lib/calc.dart', 'int add(int a, int b) => a - b;\n');
      final failing = await tool('exec_2', ['run', 'test/calc_test.dart']);
      expect(failing.exitCode, isNot(0));
      expect(failing.stdout, contains('1 failed'));
      expect(failing.stdout, contains('test/calc_test.dart: adds'));
      ledger.ingest(
        executionId: 'exec_2',
        executionDir: dir2,
        impact: TestImpact(root),
      );
      expect(ledger.read()['test/calc_test.dart']!['result'], 'failed');
      final plan3 = await tool('exec_2', [
        'plan',
        '--changed',
        'lib/calc.dart',
      ]);
      expect(
        plan3.stdout,
        contains(
          'RUN   test/calc_test.dart — last verified result for these inputs was a failure',
        ),
      );
    },
    timeout: const Timeout(Duration(minutes: 4)),
  );

  test('results whose inputs changed after the run are not recorded', () async {
    final dir = '$state/executions/exec_9';
    Directory('$dir/test_runs').createSync(recursive: true);
    final impact = TestImpact(root);
    final hash = impact.inputsHash('test/other_test.dart');
    File('$dir/test_runs/1.manifest.json').writeAsStringSync(
      jsonEncode({
        'run': 1,
        'exit_code': 0,
        'inputs_before': {'test/other_test.dart': hash},
        'inputs_after': {'test/other_test.dart': hash},
      }),
    );
    File('$dir/test_runs/1.json').writeAsStringSync(
      [
        {
          'type': 'suite',
          'suite': {'id': 0, 'path': '$root/test/other_test.dart'},
        },
        {
          'type': 'testStart',
          'test': {'id': 1, 'name': 'greets', 'suiteID': 0},
        },
        {'type': 'testDone', 'testID': 1, 'result': 'success', 'hidden': false},
        {'type': 'done', 'success': true},
      ].map(jsonEncode).join('\n'),
    );
    // The helper changed later in the task: the pass no longer applies.
    write('lib/src/helper.dart', 'String greet() => "hello";\n');
    final ledger = TestLedger(ledgerPath(state, 'demo'));
    final runs = ledger.ingest(
      executionId: 'exec_9',
      executionDir: dir,
      impact: TestImpact(root),
    );
    expect(runs.single['not_recorded'], ['test/other_test.dart']);
    expect(ledger.read(), isEmpty);
  });

  test('the guidance reaches Claude Code only when enabled', () {
    BridgeConfig config(bool on) => BridgeConfig.fromJson({
      'state_dir': state,
      'projects': [
        {
          'id': 'demo',
          'path': root,
          'change_aware_testing': on,
          'test_reuse_inputs': ['test/fixtures'],
        },
      ],
    });
    final p = config(true).projects.single;
    expect(p.changeAwareTesting, true);
    expect(p.testReuseInputs, ['test/fixtures']);
    final args = buildClaudeArgs(
      p,
      executionId: 'x',
      testTool: '/b/bridge_test',
    );
    final prompt = args[args.indexOf('--append-system-prompt') + 1];
    expect(prompt, contains('/b/bridge_test plan'));
    expect(prompt, contains('never as tests you ran'));
    final off = buildClaudeArgs(
      config(false).projects.single,
      executionId: 'x',
    );
    expect(
      off[off.indexOf('--append-system-prompt') + 1],
      isNot(contains('bridge_test')),
    );
  });
}
