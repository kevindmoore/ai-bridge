import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:ai_bridge/src/monitor/monitor_test_runs.dart';
import 'package:ai_bridge/src/testing/test_ledger.dart';
import 'package:test/test.dart';

/// Package identity must survive test-report ingestion: `frontend/test/a_test.dart` and `test/a_test.dart` are different tests,
/// whatever runner reported them. Reports and manifests below are the runners' own raw formats, ingested by the real code, not
/// hand-built canonical maps. An unparsed runner is bound to the directory it started in or, when that is ambiguous, to none.
void main() {
  const root = '/w/proj';
  const changeAware =
      'dart run tool/change_aware_tests.dart run --tests test/a_test.dart,frontend/test/a_test.dart';

  String report(
    Map<String, String> results, {
    bool complete = true,
    List<String> failed = const [],
  }) => const JsonEncoder.withIndent(' ').convert({
    'at': '2026-11-14T10:00:00Z',
    'command': 'run',
    'selected': results.length,
    'results': results,
    'failed_tests': failed,
    'completion': {
      'exit_code': complete ? 0 : 1,
      'done_success': complete ? true : null,
      'complete': complete,
    },
  });

  Map<String, Object?> change(
    String command,
    Map<String, String> results, {
    bool complete = true,
    String? cwdStart = '.',
  }) => {
    'kind': 'test',
    'command': command,
    ...validationOutcome(
      'test',
      command,
      report(
        results,
        complete: complete,
        failed: [
          for (final e in results.entries)
            if (e.value == 'fail') 'x',
        ],
      ),
      isError: false,
      startCwd: cwdStart,
      projectRoot: root,
    ).toJson(),
  };

  List<Map<String, Object?>> open(List<Map<String, Object?>> checks) =>
      ExecutionMetrics().outstandingFailures(checks);

  group('change-aware runner reports (ingested through classifyValidation)', () {
    test('the same relative name in two packages stays two results', () {
      final c = change(changeAware, {
        'frontend/test/a_test.dart': 'fail',
        'test/a_test.dart': 'pass',
      });
      expect(
        (c['files'] as Map).keys,
        unorderedEquals(['frontend/test/a_test.dart', 'test/a_test.dart']),
        reason: 'normalization must not merge packages',
      );
      expect((c['files'] as Map)['frontend/test/a_test.dart'], 'fail');
      expect((c['files'] as Map)['test/a_test.dart'], 'pass');
    });

    test('a pass of the OTHER package clears nothing; the same package does', () {
      final fail = change(changeAware, {'frontend/test/a_test.dart': 'fail'});
      final other = change(
        'dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
        {'test/a_test.dart': 'pass'},
      );
      final same = change(
        'dart run tool/change_aware_tests.dart run --tests frontend/test/a_test.dart',
        {'frontend/test/a_test.dart': 'pass'},
      );
      expect(open([fail, other]), hasLength(1));
      expect(open([fail, same]), isEmpty);
    });

    test(
      'absolute and relative spellings of one file are one identity; an absolute path outside the project is another',
      () {
        final fail = change(changeAware, {
          '/w/proj/frontend/test/a_test.dart': 'fail',
        });
        expect(
          open([
            fail,
            change(changeAware, {'frontend/test/a_test.dart': 'pass'}),
          ]),
          isEmpty,
        );
        expect(
          open([
            fail,
            change(changeAware, {'./frontend/test/a_test.dart': 'pass'}),
          ]),
          isEmpty,
        );
        expect(
          open([
            fail,
            change(changeAware, {
              '/elsewhere/frontend/test/a_test.dart': 'pass',
            }),
          ]),
          hasLength(1),
        );
      },
    );

    test(
      'a partial report (not complete, or only some files) never clears',
      () {
        final fail = change(changeAware, {
          'frontend/test/a_test.dart': 'fail',
          'test/a_test.dart': 'fail',
        });
        expect(
          open([
            fail,
            change(changeAware, {'frontend/test/a_test.dart': 'pass'}),
          ]),
          hasLength(1),
          reason: 'covers only one of two failing identities',
        );
        expect(
          open([
            fail,
            change(changeAware, {
              'frontend/test/a_test.dart': 'pass',
              'test/a_test.dart': 'pass',
            }, complete: false),
          ]),
          hasLength(1),
        );
        expect(
          open([
            fail,
            change(changeAware, {
              'frontend/test/a_test.dart': 'pass',
              'test/a_test.dart': 'pass',
            }),
          ]),
          isEmpty,
        );
      },
    );
  });

  group('an unparsed runner is bound to the directory it STARTED in', () {
    Map? scope(String c) => testScope(c, startCwd: '.', projectRoot: root);

    test(
      'a runner in the root followed by cd frontend is not attributed to frontend',
      () {
        final s = scope('$changeAware; cd frontend')!;
        expect(
          s['cwd'],
          isNot('frontend'),
          reason: 'the final directory is not where the runner ran',
        );
        expect(s['cwd'], '(unknown)', reason: 'ambiguous: fail closed');
        expect(s.containsKey('ids'), isFalse);
      },
    );

    test(
      'leading cd statements bind an unparsed runner; any cd after another statement is ambiguous (fail closed); an unmoved shell is proven',
      () {
        expect(
          scope('cd frontend && $changeAware')!['cwd'],
          'frontend',
          reason:
              'the cd precedes the runner and nothing moves the shell after it',
        );
        expect(scope('X=1; cd frontend; $changeAware')!['cwd'], 'frontend');
        expect(
          scope('echo start; cd frontend; $changeAware')!['cwd'],
          '(unknown)',
          reason: 'a cd after another statement is not decidable',
        );
        expect(scope('cd frontend; $changeAware; cd ..')!['cwd'], '(unknown)');
        expect(
          scope('(cd frontend && $changeAware)')!['cwd'],
          '(unknown)',
          reason: 'a subshell or group is not followed',
        );
        expect(scope(changeAware)!['cwd'], '.');
        expect(
          testScope(
            changeAware,
            startCwd: 'frontend',
            projectRoot: root,
          )['cwd'],
          'frontend',
        );
      },
    );

    test(
      'a parsed dart/flutter test keeps its own invocation directory despite a trailing cd',
      () {
        expect(
          scope('flutter test test/a_test.dart; cd frontend')!['cwd'],
          '.',
        );
        expect(
          scope('cd frontend; flutter test test/a_test.dart; cd ..')!['cwd'],
          'frontend',
        );
      },
    );

    test(
      'end to end: the root runner reports test/a_test.dart; a later frontend pass cannot clear it, and nothing clears an ambiguous one',
      () {
        Map<String, Object?> run(
          String c,
          Map<String, String> r, {
          String? start,
        }) => change(c, r, cwdStart: start ?? '.');
        final fail = run('$changeAware; cd frontend', {
          'test/a_test.dart': 'fail',
        });
        final frontendPass = run(
          'dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
          {'test/a_test.dart': 'pass'},
          start: 'frontend',
        );
        expect(
          open([fail, frontendPass]),
          hasLength(1),
          reason: 'ambiguous failure identity',
        );
        final rootFail = run(
          'dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
          {'test/a_test.dart': 'fail'},
        );
        expect(
          open([rootFail, frontendPass]),
          hasLength(1),
          reason: 'different package',
        );
        expect(
          open([
            rootFail,
            run(
              'dart run tool/change_aware_tests.dart run --tests test/a_test.dart',
              {'test/a_test.dart': 'pass'},
            ),
          ]),
          isEmpty,
        );
      },
    );
  });

  group('bridge_test raw report and manifest (bridgeTestRun)', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('m106-bt-'));
    tearDown(() => dir.deleteSync(recursive: true));

    List<String> reportLines(Map<String, String> suites, {bool done = true}) {
      final lines = <Map>[];
      var i = 0;
      for (final e in suites.entries) {
        lines
          ..add({
            'type': 'suite',
            'suite': {'id': i, 'path': e.key},
          })
          ..add({
            'type': 'testStart',
            'test': {'id': i + 100, 'name': 't', 'suiteID': i},
          })
          ..add({
            'type': 'testDone',
            'testID': i + 100,
            'result': e.value == 'pass' ? 'success' : 'failure',
            'hidden': false,
            'skipped': false,
          });
        i++;
      }
      if (done) lines.add({'type': 'done', 'success': true});
      return lines.map(jsonEncode).toList();
    }

    Map<String, Object?>? ingest(
      Map<String, String> suites, {
      Map<String, Object?> manifestExtra = const {},
      bool done = true,
      String execution = 'exec_1',
    }) {
      File('${testRunsDir(dir.path)}/1.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('${reportLines(suites, done: done).join('\n')}\n');
      final hashes = {
        for (final k in suites.keys)
          k.startsWith('/w/proj/') ? k.substring(8) : k: 'h-$k',
      };
      File('${testRunsDir(dir.path)}/1.manifest.json').writeAsStringSync(
        jsonEncode({
          'run': 1,
          'execution_id': execution,
          'full': false,
          'inputs_before': hashes,
          'inputs_after': hashes,
          ...manifestExtra,
        }),
      );
      return bridgeTestRun(dir.path, 'exec_1', 1, root);
    }

    test(
      'two packages with the same relative test name stay distinct in the ingested results',
      () {
        final r = ingest(
          {'test/a_test.dart': 'pass', 'frontend/test/a_test.dart': 'fail'},
          manifestExtra: {'root': root},
        )!;
        expect(
          (r['files'] as Map).keys,
          unorderedEquals(['test/a_test.dart', 'frontend/test/a_test.dart']),
        );
        expect((r['files'] as Map)['frontend/test/a_test.dart'], 'fail');
        expect((r['files'] as Map)['test/a_test.dart'], 'pass');
      },
    );

    test(
      'the runner root is proven only by a manifest that records it and equals the project root',
      () {
        expect(
          ingest(
            {'test/a_test.dart': 'pass'},
            manifestExtra: {'root': root},
          )!['files_root'],
          '.',
        );
        expect(
          ingest({'test/a_test.dart': 'pass'})!['files_root'],
          isNull,
          reason: 'no root recorded: not guessed',
        );
        expect(
          ingest(
            {'test/a_test.dart': 'pass'},
            manifestExtra: {'root': null},
          )!['files_root'],
          isNull,
        );
        expect(
          ingest(
            {'test/a_test.dart': 'pass'},
            manifestExtra: {'root': ''},
          )!['files_root'],
          isNull,
        );
        expect(
          ingest(
            {'test/a_test.dart': 'pass'},
            manifestExtra: {'root': '/other/repo'},
          )!['files_root'],
          isNull,
          reason: 'a different root does not prove the project root',
        );
      },
    );

    test('a manifest bound to another execution is rejected', () {
      expect(
        ingest(
          {'test/a_test.dart': 'pass'},
          manifestExtra: {'root': root},
          execution: 'exec_other',
        ),
        isNull,
      );
    });

    test(
      'resolution through the real ingested maps: same package clears, the other package and unrooted manifests do not',
      () {
        Map<String, Object?> check(
          String status,
          Map<String, Object?> run,
          int seq,
        ) => {
          'seq': seq,
          'kind': 'test',
          'status': status,
          'command': 'bridge_test run',
          ...run,
        };
        final failRun = ingest(
          {'frontend/test/a_test.dart': 'fail'},
          manifestExtra: {'root': root},
        )!;
        final fail = check('failed', failRun, 1);
        final otherPass = check(
          'passed',
          ingest({'test/a_test.dart': 'pass'}, manifestExtra: {'root': root})!,
          2,
        );
        final samePass = check(
          'passed',
          ingest(
            {'frontend/test/a_test.dart': 'pass'},
            manifestExtra: {'root': root},
          )!,
          2,
        );
        final unrooted = check(
          'passed',
          ingest({'frontend/test/a_test.dart': 'pass'})!,
          2,
        );
        expect(open([fail, otherPass]), hasLength(1));
        expect(
          open([fail, unrooted]),
          hasLength(1),
          reason: 'the pass has no proven root',
        );
        expect(open([fail, samePass]), isEmpty);
        final unrootedFail = check(
          'failed',
          ingest({'frontend/test/a_test.dart': 'fail'})!,
          1,
        );
        expect(
          open([unrootedFail, samePass]),
          hasLength(1),
          reason: 'the failure has no proven root',
        );
      },
    );

    test(
      'full-suite flags count only with a proven root and only for that root',
      () {
        Map<String, Object?> check(
          String status,
          Map<String, Object?> run,
          int seq,
        ) => {
          'seq': seq,
          'kind': 'test',
          'status': status,
          'command': 'bridge_test run',
          ...run,
        };
        final fail = check(
          'failed',
          ingest({'test/a_test.dart': 'fail'}, manifestExtra: {'root': root})!,
          1,
        );
        final full = check(
          'passed',
          ingest(
            {'test/a_test.dart': 'pass'},
            manifestExtra: {'root': root, 'full': true},
          )!,
          2,
        );
        final fullNoRoot = check(
          'passed',
          ingest({'test/a_test.dart': 'pass'}, manifestExtra: {'full': true})!,
          2,
        );
        expect(open([fail, full]), isEmpty);
        expect(open([fail, fullNoRoot]), hasLength(1));
      },
    );

    test(
      'a partial report (no terminal done) leaves the file unconfirmed and clears nothing',
      () {
        final r = ingest(
          {'frontend/test/a_test.dart': 'pass'},
          manifestExtra: {'root': root},
          done: false,
        )!;
        expect((r['files'] as Map)['frontend/test/a_test.dart'], isNot('pass'));
      },
    );
  });
}
