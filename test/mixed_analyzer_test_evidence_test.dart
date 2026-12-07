import 'package:ai_bridge/src/monitor/monitor_classify.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:test/test.dart';

/// Combined `test; analyze` commands (Acme App P1, 2026-11-02): an
/// analyzer warning beside a runner that reported zero failures must not
/// become a failing test, and a later verified run supersedes it only when
/// it covers the same check family and scope. The sequences below are
/// synthetic; no event identifier is special-cased.
void main() {
  var seq = 0;
  Map<String, Object?> check(
    String command,
    String output, {
    bool error = false,
  }) {
    final kind = validationKind(command) ?? 'other';
    return {
      'seq': seq += 100,
      'kind': kind,
      'command': command,
      ...validationOutcome(kind, command, output, isError: error).toJson(),
    };
  }

  List<Map<String, Object?>> outstanding(List<Map<String, Object?>> checks) =>
      ExecutionMetrics().outstandingFailures(checks);

  const heredoc =
      "cat > test/area/new_test.dart <<'E'\n"
      "import 'package:flutter_test/flutter_test.dart';\n"
      "import '../../tool/unused.dart';\n"
      'void main() { test(\'x\', () {}); }\n'
      'E\n';
  const mixed =
      '${heredoc}cd app && dart analyze test/area tool/area; '
      'flutter test test/area';
  const warning =
      'Analyzing area, area...\n'
      "warning - test/area/new_test.dart:2:8 - Unused import: 'x'. Try "
      'removing the import directive. - unused_import\n'
      '1 issue found.\n'
      '00:01 +21: All tests passed!';
  const fixedCommand =
      "sed -i '' '/unused.dart/d' test/area/new_test.dart && dart analyze "
      'test/area tool/area | tail -1; flutter test test/area test/other '
      '> /tmp/t.log 2>&1; echo "tests exit=\$?"; tail -1 /tmp/t.log';
  const fixedOutput =
      'No issues found!\ntests exit=0\n00:01 +95: All tests passed!';

  group('analyzer and test results stay separate', () {
    test('an analyzer warning with zero runner failures is an analyzer '
        'failure, not a failing test', () {
      final c = check(mixed.replaceFirst('cd app && ', ''), warning);
      expect(c['status'], 'failed', reason: 'the analyzer policy is kept');
      expect(c['failure_family'], 'analyzer');
      expect(c['failed'], 0);
      expect((c['tests'] as Map)['status'], 'passed');
      expect((c['tests'] as Map)['passed'], 21);
      expect((c['analyzer'] as Map)['status'], 'failed');
    });

    test('a title names the check, not the here-document source', () {
      final name = executableCommand(mixed);
      expect(name, startsWith('cd app && dart analyze'));
      expect(name, isNot(contains('flutter_test')));
      expect(
        executableCommand("cat > a <<'E'\nimport 'x';"),
        startsWith('cat > a'),
      );
    });

    test('a genuine test failure is reported as one', () {
      final c = check(
        'dart analyze test/area; flutter test test/area',
        'No issues found!\n00:01 +3 -1: Some tests failed.',
      );
      expect(c['failure_family'], 'test');
    });

    test('both failing is kept as both', () {
      final c = check(
        'dart analyze test/area; flutter test test/area',
        'Analyzing a...\nerror - a.dart:1:1 - bad - bad_code\n'
            '1 issue found.\n00:01 +3 -1: Some tests failed.',
      );
      expect(c['failure_family'], 'test_and_analyzer');
    });

    test('a clean combined run has no failure family', () {
      final c = check(
        'dart analyze test/area; flutter test test/area',
        'Analyzing a...\nNo issues found!\n00:01 +3: All tests passed!',
      );
      expect(c['status'], 'passed');
      expect(c['failure_family'], isNull);
    });
  });

  group('supersession needs proven coverage of the same family and scope', () {
    late Map<String, Object?> failed;
    setUp(() {
      seq = 0;
      failed = check(mixed.replaceFirst('cd app && ', ''), warning);
    });

    test('a later verified run covering the analyzer scope and the tests '
        'supersedes it', () {
      final later = check(fixedCommand, fixedOutput);
      expect(later['status'], 'passed');
      expect(
        (later['analyzer'] as Map)['status'],
        'passed',
        reason: 'the analyzer line survives `| tail -1`',
      );
      expect(failureResolvedBy(failed, [later]), same(later));
      expect(outstanding([failed, later]), isEmpty);
      // History is untouched: the failure is still a failed check.
      expect(failed['status'], 'failed');
    });

    test('a broader passing suite covers a narrower one', () {
      final later = check(fixedCommand, fixedOutput);
      expect(
        later['scope'],
        containsPair('dirs', ['test/area/', 'test/other/']),
      );
      expect(outstanding([failed, later]), isEmpty);
    });

    test('a passing run of an unrelated directory does not clear it', () {
      final other = check(
        'dart analyze lib/elsewhere | tail -1; flutter test test/elsewhere',
        'No issues found!\n00:01 +9: All tests passed!',
      );
      expect(outstanding([failed, other]), hasLength(1));
    });

    test('an analyzer pass for only part of the scope does not clear it', () {
      final partial = check(
        'dart analyze tool/area | tail -1; flutter test test/area',
        'No issues found!\n00:01 +9: All tests passed!',
      );
      expect(outstanding([failed, partial]), hasLength(1));
    });

    test('tests passing without any analyzer verdict do not clear it', () {
      final testsOnly = check(
        'flutter test test/area',
        '00:01 +21: All tests passed!',
      );
      expect(outstanding([failed, testsOnly]), hasLength(1));
    });

    test(
      'an analyzer pass from another working directory does not clear it',
      () {
        final elsewhere = check(
          'cd other && dart analyze test/area tool/area | tail -1; '
              'flutter test test/area',
          'No issues found!\n00:01 +9: All tests passed!',
        );
        expect(outstanding([failed, elsewhere]), hasLength(1));
      },
    );

    test('an earlier pass does not clear a later failure', () {
      final earlier = check(fixedCommand, fixedOutput);
      final later = check(mixed.replaceFirst('cd app && ', ''), warning);
      expect(outstanding([earlier, later]), hasLength(1));
    });

    test('a genuine test failure needs the tests covered too', () {
      final testFail = check(
        'dart analyze test/area | tail -1; flutter test test/area',
        'Analyzing a...\nerror - a.dart:1:1 - bad - bad_code\n'
            '1 issue found.\n00:01 +3 -1: Some tests failed.',
      );
      final analyzerOnlyFix = check(
        'dart analyze test/area | tail -1; flutter test test/narrow/a_test.dart',
        'No issues found!\n00:01 +1: All tests passed!',
      );
      expect(outstanding([testFail, analyzerOnlyFix]), hasLength(1));
    });
  });

  group('misleading evidence never counts as a pass', () {
    test(
      'a clean line the command echoed itself is not an analyzer verdict',
      () {
        final c = check(
          'echo "No issues found!"; dart analyze test/area | tail -1',
          'No issues found!',
        );
        expect((c['analyzer'] as Map)['status'], 'unknown');
      },
    );

    test('a clean-looking line through another pipe is not a verdict', () {
      final c = check(
        'dart analyze test/area | grep -v zzz',
        'No issues found!',
      );
      expect((c['analyzer'] as Map)['status'], 'unknown');
    });

    test('exit 0 of an outer pipeline proves nothing', () {
      final c = check('flutter test test/area | tail -3', 'done');
      expect(c['status'], 'unknown');
      final failed = check(
        'flutter test test/area',
        '00:01 +3 -1: Some tests failed.',
      );
      expect(outstanding([failed, c]), hasLength(1));
    });

    test('a failed pipeline with no summary is a command error', () {
      final c = check(
        'flutter test test/area 2>&1 | grep Expected',
        'Exit code 1',
        error: true,
      );
      expect(c['status'], 'command_error');
      expect(outstanding([c]), hasLength(1));
    });

    test('ambiguous analyzer output with two invocations is unproven', () {
      final c = check(
        'dart analyze a | tail -1; dart analyze b | tail -1',
        'No issues found!\nNo issues found!',
      );
      expect(c['analyzer'], isNull);
    });

    test('severity lost to tail keeps the failure unresolved', () {
      final cut = check('dart analyze test/area | tail -1', '1 issue found.');
      expect(cut['status'], isNot('passed'));
    });
  });
}
