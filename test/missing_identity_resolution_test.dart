import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:test/test.dart';

/// Records written before directory provenance existed, or whose directory is null or unknown, must NEVER clear a test failure by
/// relative file names, an unproven whole-suite pass or a `full_suite` flag: nothing proves which package they ran in. Only
/// independently retained identity establishes it: a proven directory (`scope.cwd` with identities) or a runner manifest bound to
/// the execution (`files_root`). Explicit old-record maps below omit cwd and identity fields on purpose; they are not produced by
/// today's classifier.
void main() {
  List<Map<String, Object?>> open(List<Map<String, Object?>> checks) =>
      ExecutionMetrics().outstandingFailures(checks);

  Map<String, Object?> record(
    String status, {
    List<String> files = const ['test/a_test.dart'],
    List<String> dirs = const [],
    Object? scopeCwd = 'absent',
    List<String>? ids,
    Map<String, Object?>? reported,
    String? filesRoot,
    bool fullSuite = false,
    bool noScope = false,
    String command = 'flutter test test/a_test.dart',
    int seq = 0,
  }) => {
    'seq': seq,
    'kind': 'test',
    'status': status,
    'command': command,
    if (!noScope)
      'scope': {
        'files': files,
        'dirs': dirs,
        'name': null,
        if (scopeCwd != 'absent') 'cwd': scopeCwd,
        if (ids != null) ...{'ids': ids, 'dir_ids': <String>[]},
        'reported': ?reported,
      },
    if (reported != null || filesRoot != null)
      'files': {for (final f in files) f: status == 'failed' ? 'fail' : 'pass'},
    'files_root': ?filesRoot,
    if (fullSuite) 'full_suite': true,
  };

  group('old records without provenance leave the failure open', () {
    test('matching relative files, both without cwd or identity fields', () {
      expect(
        open([record('failed', seq: 1), record('passed', seq: 2)]),
        hasLength(1),
      );
    });

    test('an unproven whole-suite pass (no files, no cwd)', () {
      expect(
        open([
          record('failed', seq: 1),
          record('passed', files: const [], seq: 2),
        ]),
        hasLength(1),
      );
    });

    test(
      'a failing whole suite and a whole-suite pass, neither with a directory',
      () {
        expect(
          open([
            record('failed', files: const [], seq: 1),
            record('passed', files: const [], seq: 2),
          ]),
          hasLength(1),
        );
      },
    );

    test('missing scope: the command text alone proves no directory', () {
      expect(
        open([
          record('failed', noScope: true, seq: 1),
          record('passed', noScope: true, seq: 2),
        ]),
        hasLength(1),
      );
      expect(
        open([
          record('failed', noScope: true, seq: 1),
          record('passed', noScope: true, command: 'flutter test', seq: 2),
        ]),
        hasLength(1),
      );
    });

    test('an explicit null cwd on both sides', () {
      expect(
        open([
          record('failed', scopeCwd: null, seq: 1),
          record('passed', scopeCwd: null, seq: 2),
        ]),
        hasLength(1),
      );
    });

    test('a full_suite flag alone is not identity', () {
      expect(
        open([
          record('failed', seq: 1),
          record('passed', files: const [], fullSuite: true, seq: 2),
        ]),
        hasLength(1),
      );
      expect(
        open([
          record('failed', files: const [], seq: 1),
          record('passed', files: const [], fullSuite: true, seq: 2),
        ]),
        hasLength(1),
      );
    });

    test(
      'mixed: a proven failure with an unproven pass, and an unproven failure with a proven pass',
      () {
        final proven = record(
          'passed',
          scopeCwd: '.',
          ids: ['test/a_test.dart'],
          seq: 2,
        );
        expect(
          open([
            record('failed', scopeCwd: '.', ids: ['test/a_test.dart'], seq: 1),
            record('passed', seq: 2),
          ]),
          hasLength(1),
        );
        expect(open([record('failed', seq: 1), proven]), hasLength(1));
      },
    );

    test('an unknown directory on either side', () {
      expect(
        open([
          record('failed', scopeCwd: '(unknown)', seq: 1),
          record('passed', scopeCwd: '(unknown)', seq: 2),
        ]),
        hasLength(1),
      );
    });
  });

  group('runner per-file reports', () {
    test(
      'without a proven root, on either or both sides, they clear nothing',
      () {
        Map<String, Object?> r(String s, {String? root, int seq = 0}) => record(
          s,
          filesRoot: root,
          seq: seq,
          noScope: true,
          command: 'dart run tool/change_aware_tests.dart run',
        );
        expect(open([r('failed', seq: 1), r('passed', seq: 2)]), hasLength(1));
        expect(
          open([r('failed', root: '.', seq: 1), r('passed', seq: 2)]),
          hasLength(1),
        );
        expect(
          open([r('failed', seq: 1), r('passed', root: '.', seq: 2)]),
          hasLength(1),
        );
      },
    );

    test(
      'with a proven root on both sides (runner manifest bound to the execution) they clear',
      () {
        Map<String, Object?> r(String s, int seq) => record(
          s,
          filesRoot: '.',
          seq: seq,
          noScope: true,
          command: 'bridge_test run test/a_test.dart',
        );
        expect(open([r('failed', 1), r('passed', 2)]), isEmpty);
      },
    );

    test(
      'with proven directories (identities from the tracked shell directory) the same package clears, another does not',
      () {
        Map<String, Object?> r(String s, String cwd, int seq) => record(
          s,
          scopeCwd: cwd,
          reported: {
            cwd == '.' ? 'test/a_test.dart' : '$cwd/test/a_test.dart':
                s == 'failed' ? 'fail' : 'pass',
          },
          ids: [],
          seq: seq,
        );
        expect(open([r('failed', '.', 1), r('passed', '.', 2)]), isEmpty);
        expect(
          open([r('failed', '.', 1), r('passed', 'frontend', 2)]),
          hasLength(1),
        );
      },
    );

    test(
      'a full_suite flag with a proven runner root clears only what that root runs; without the root it clears nothing',
      () {
        final fail = record(
          'failed',
          filesRoot: '.',
          noScope: true,
          command: 'bridge_test run test/a_test.dart',
          seq: 1,
        );
        Map<String, Object?> suite({String? root}) => {
          ...record(
            'passed',
            files: const [],
            filesRoot: root,
            noScope: true,
            command: 'bridge_test run --full',
            seq: 2,
          ),
          'full_suite': true,
        };
        expect(open([fail, suite(root: '.')]), isEmpty);
        expect(open([fail, suite()]), hasLength(1));
      },
    );
  });

  group('positive controls: proven identity still clears', () {
    test('the same file, proven in the same directory', () {
      expect(
        open([
          record('failed', scopeCwd: '.', ids: ['test/a_test.dart'], seq: 1),
          record('passed', scopeCwd: '.', ids: ['test/a_test.dart'], seq: 2),
        ]),
        isEmpty,
      );
    });

    test('the whole suite of the same proven package', () {
      expect(
        open([
          record(
            'failed',
            scopeCwd: 'frontend',
            ids: ['frontend/test/a_test.dart'],
            seq: 1,
          ),
          record(
            'passed',
            files: const [],
            scopeCwd: 'frontend',
            ids: [],
            seq: 2,
          ),
        ]),
        isEmpty,
      );
    });

    test(
      'proven but different packages with the same relative name stay open',
      () {
        expect(
          open([
            record('failed', scopeCwd: '.', ids: ['test/a_test.dart'], seq: 1),
            record(
              'passed',
              scopeCwd: 'frontend',
              ids: ['frontend/test/a_test.dart'],
              seq: 2,
            ),
          ]),
          hasLength(1),
        );
        expect(
          open([
            record('failed', scopeCwd: '.', ids: ['test/a_test.dart'], seq: 1),
            record(
              'passed',
              files: const [],
              scopeCwd: 'frontend',
              ids: [],
              seq: 2,
            ),
          ]),
          hasLength(1),
        );
      },
    );
  });
}
