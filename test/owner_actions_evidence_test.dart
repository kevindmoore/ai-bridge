import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a source here-document does not add package imports to executed test coverage',
    () {
      const command =
          "cat > test/v4_answer/gemma2_integrity_test.dart <<'EOF'\nimport 'package:flutter_test/flutter_test.dart';\nimport 'unrelated_test.dart';\nEOF\nflutter test test/v4_answer 2>&1 | tail -2";
      final f = {
        'kind': 'test',
        'status': 'failed',
        ...validationOutcome(
          'test',
          command,
          '+13 -3: Some tests failed.',
          isError: false,
        ).toJson(),
      };
      final p = {
        'kind': 'test',
        ...validationOutcome(
          'test',
          'flutter test test/v4_answer 2>&1 | tail -2',
          '+39: All tests passed!',
          isError: false,
        ).toJson(),
      };
      // The here-document only writes the file; the executed run names the directory, so that is the coverage.
      expect((f['scope'] as Map)['files'], isEmpty);
      expect((f['scope'] as Map)['dirs'], ['test/v4_answer/']);
      expect(failureResolvedBy(f, [p]), p);
      final unrelated = {
        'kind': 'test',
        ...validationOutcome(
          'test',
          'flutter test test/other',
          '+39: All tests passed!',
          isError: false,
        ).toJson(),
      };
      expect(failureResolvedBy(f, [unrelated]), isNull);
    },
  );
  test('a passing analyzer cannot stand in for an unobserved test result', () {
    final o = validationOutcome(
      'test',
      'flutter test test/one_test.dart; dart analyze',
      'No issues found!',
      isError: false,
    );
    expect(o.status, 'unknown');
    expect(canResolve({'kind': 'test', ...o.toJson()}), false);
  });
  test(
    'a shell here-string retains the explicit test scope on the next line',
    () {
      final scope = testScope('cat <<<EOF\ndart test test/b_test.dart');
      expect(scope['files'], ['test/b_test.dart']);
      final unknown = testScope("cat <<'EOF'\nnot terminated");
      expect(unknown['files'], ['(unproven shell scope)']);
      expect(
        failureResolvedBy(
          {'kind': 'test', 'status': 'failed', 'scope': unknown},
          [
            {'kind': 'test', 'status': 'passed', 'scope': unknown},
          ],
        ),
        isNull,
      );
      final f = {
        'kind': 'test',
        'status': 'failed',
        'scope': {
          'files': ['test/a_test.dart'],
          'dirs': <String>[],
          'name': null,
        },
      };
      final p = {'kind': 'test', 'status': 'passed', 'scope': scope};
      expect(failureResolvedBy(f, [p]), isNull);
    },
  );
}
