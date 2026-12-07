import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:test/test.dart';

/// A later pass clears a test failure only for the SAME test identity: the file resolved against the directory (package) its
/// run started in. A passing relative file name in another package, in an unknown directory, or in a run whose directory was never
/// proven clears nothing; genuine alternate spellings of the same file (./x, absolute inside the project) still do.
void main() {
  const root = '/w/proj';
  const failed = '00:01 +3 -1: Some tests failed.';
  const passed = '00:01 +4: All tests passed!';

  Map<String, Object?> check(String command, String output) => {
    'kind': 'test',
    'command': command,
    ...validationOutcome(
      'test',
      command,
      output,
      isError: false,
      startCwd: '.',
      projectRoot: root,
    ).toJson(),
  };

  List<Map<String, Object?>> open(List<Map<String, Object?>> checks) =>
      ExecutionMetrics().outstandingFailures(checks);

  group('explicit files', () {
    test(
      'the same file in the same package clears the failure, including alternate spellings of that file',
      () {
        final fail = check('flutter test test/a_test.dart', failed);
        for (final spelling in [
          'flutter test test/a_test.dart',
          'flutter test ./test/a_test.dart',
          'flutter test /w/proj/test/a_test.dart',
          'cd /w/proj; flutter test test/a_test.dart',
        ]) {
          expect(
            open([fail, check(spelling, passed)]),
            isEmpty,
            reason: spelling,
          );
        }
      },
    );

    test(
      'identical test/a_test.dart in ANOTHER package clears nothing, from either side',
      () {
        final backend = check('flutter test test/a_test.dart', failed);
        final frontendPass = check(
          'cd frontend; flutter test test/a_test.dart',
          passed,
        );
        expect(open([backend, frontendPass]), hasLength(1));
        final frontendFail = check(
          'cd /w/proj/frontend; flutter test test/a_test.dart',
          failed,
        );
        final backendPass = check('flutter test test/a_test.dart', passed);
        expect(open([frontendFail, backendPass]), hasLength(1));
        // The right package does clear it.
        expect(
          open([
            frontendFail,
            check('cd frontend; flutter test test/a_test.dart', passed),
          ]),
          isEmpty,
        );
      },
    );

    test(
      'a package that the shell cannot resolve is never guessed: unknown directory on either side clears nothing',
      () {
        final fail = check('flutter test test/a_test.dart', failed);
        expect(
          open([
            fail,
            check(r'cd $PKG; flutter test test/a_test.dart', passed),
          ]),
          hasLength(1),
        );
        final unknownFail = check(
          r'cd $PKG; flutter test test/a_test.dart',
          failed,
        );
        expect(
          open([unknownFail, check('flutter test test/a_test.dart', passed)]),
          hasLength(1),
        );
        expect(
          open([
            unknownFail,
            check(r'cd $PKG; flutter test test/a_test.dart', passed),
          ]),
          hasLength(1),
        );
      },
    );

    test('a package outside the project is its own identity', () {
      final fail = check(
        'cd /other/pkg; flutter test test/a_test.dart',
        failed,
      );
      expect(
        open([fail, check('flutter test test/a_test.dart', passed)]),
        hasLength(1),
      );
      expect(
        open([
          fail,
          check('cd /other/pkg; flutter test ./test/a_test.dart', passed),
        ]),
        isEmpty,
      );
    });

    test(
      'an explicit file in another package does not clear a whole-suite failure of this one',
      () {
        final suiteFail = check('flutter test', failed);
        expect(
          open([
            suiteFail,
            check('cd frontend; flutter test test/a_test.dart', passed),
          ]),
          hasLength(1),
        );
        expect(
          open([suiteFail, check('flutter test test/a_test.dart', passed)]),
          hasLength(1),
          reason: 'one file is not the suite',
        );
      },
    );

    test(
      'a path spelled through another directory is not the same file (cd app ./test vs the project test)',
      () {
        final appFail = check(
          'cd app && flutter test ./test/a_test.dart',
          failed,
        );
        expect(
          open([
            appFail,
            check('flutter test /w/proj/test/a_test.dart', passed),
          ]),
          hasLength(1),
        );
        expect(
          open([
            appFail,
            check(
              'cd /w/proj/app && flutter test /w/proj/app/test/a_test.dart',
              passed,
            ),
          ]),
          isEmpty,
        );
      },
    );
  });

  group('whole-suite and directory passes', () {
    test(
      'a whole-suite pass in the same package clears it; in another package it does not',
      () {
        final fail = check('flutter test test/a_test.dart', failed);
        expect(open([fail, check('flutter test', passed)]), isEmpty);
        expect(
          open([fail, check('cd frontend; flutter test', passed)]),
          hasLength(1),
        );
        expect(
          open([fail, check(r'cd $PKG; flutter test', passed)]),
          hasLength(1),
        );
      },
    );

    test(
      'a whole-suite failure is cleared only by the whole suite of the same package',
      () {
        final fail = check('cd frontend; flutter test', failed);
        expect(
          open([fail, check('cd frontend; flutter test', passed)]),
          isEmpty,
        );
        expect(open([fail, check('flutter test', passed)]), hasLength(1));
      },
    );

    test('a directory pass clears files under it in the same package only', () {
      final fail = check('flutter test test/x/a_test.dart', failed);
      expect(open([fail, check('flutter test test/x/', passed)]), isEmpty);
      expect(
        open([fail, check('cd frontend; flutter test test/x/', passed)]),
        hasLength(1),
      );
      expect(open([fail, check('flutter test test/y/', passed)]), hasLength(1));
    });
  });
}
