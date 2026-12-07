import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_classify.dart';
import 'package:ai_bridge/src/monitor/monitor_metrics.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Failure resolution (Acme App exec_20261027_170715_9a9e0d, 2026-10-27):
/// a test failure stays in history, and is resolved only by a later run the
/// Bridge verified from the runner's own output that covers the same test
/// files. Every consumer reads that one result: the error report, test
/// evidence, the completion record, the continuation decision and the
/// monitor.
void main() {
  // The project's change-aware runner, as configured for Acme App.
  const changeAware =
      r'(^|[;&|(]\s*)(fvm\s+)?dart\s+run\s+tool/change_aware_tests\.dart\s+run\b';

  // ev_20700: a compound, piped flutter test run with one stale assertion.
  const failingCommand =
      "sed -i '' '140s/environment: env)/environment: env, ambient: "
      "Platform.environment)/' test/change_aware_tests_test.dart && dart "
      'format test/change_aware_tests_test.dart >/dev/null && flutter test '
      'test/change_aware_cli_test.dart test/change_aware_tests_test.dart 2>&1 '
      r'| grep -v "^\s*$" | grep -A10 "Expected\|Error\|All tests\|Some tests" '
      '| head -60';
  const failingOutput =
      "  Expected: 'files, imports, global inputs or runtime changed'\n"
      "    Actual: 'files, imports, global inputs, runtime or environment "
      "changed'\n"
      '  test/change_aware_tests_test.dart 209:7             main.<fn>.<fn>\n'
      '00:01 +18 -1: Some tests failed.';

  // ev_21100: the corrected assertion, then the change-aware runner piped
  // into tail; its JSON report is the verified evidence.
  const passingCommand =
      "sed -i '' \"s/'files, imports, global inputs or runtime changed'/'files, "
      "imports, global inputs, runtime or environment changed'/\" "
      'test/change_aware_tests_test.dart && dart format '
      'test/change_aware_tests_test.dart >/dev/null && dart run '
      'tool/change_aware_tests.dart run --tests test/change_aware_cli_test.dart,'
      'test/change_aware_tests_test.dart,test/live_search_history_test.dart '
      '2>&1 | tail -40';
  String report({
    Map<String, String> results = const {
      'test/change_aware_cli_test.dart': 'pass',
      'test/change_aware_tests_test.dart': 'pass',
      'test/live_search_history_test.dart': 'pass',
    },
    bool complete = true,
    List<String> failed = const [],
  }) =>
      'Running build hooks...Running build hooks...'
      '${const JsonEncoder.withIndent(' ').convert({
        'at': '2026-10-27T17:13:27.293523Z',
        'command': 'run',
        'changed_files': [],
        'selected': results.length,
        'reused': {},
        'to_run': {for (final k in results.keys) k: 'no recorded result'},
        'not_verified': 'every unselected test; this is not a full-suite result',
        'flutter_exit_code': complete ? 0 : 1,
        'completion': {'exit_code': complete ? 0 : 1, 'done_success': complete ? true : null, 'complete': complete},
        'results': results,
        'failed_tests': failed,
        'wall_ms': 4194,
      })}';

  group('the shared resolution rule', () {
    final patterns = [RegExp(changeAware)];
    Map<String, Object?> check(
      String command,
      String output, {
      bool error = false,
      String? projectRoot,
    }) => {
      'kind': validationKind(command, patterns) == 'test' ? 'test' : 'other',
      'command': command,
      ...validationOutcome('test', command, output, isError: error, projectRoot: projectRoot).toJson(),
    };
    List<Map<String, Object?>> outstanding(List<Map<String, Object?>> checks) =>
        ExecutionMetrics().outstandingFailures(checks);
    final fail = check(failingCommand, failingOutput);

    test('the real ev_20700 -> ev_21100 sequence: the runner report is a '
        'verified pass of the same files and resolves the failure', () {
      expect(
        validationKind(passingCommand),
        isNull,
        reason: 'not a test command without the project pattern',
      );
      expect(validationKind(passingCommand, patterns), 'test');
      expect(fail['status'], 'failed');
      final pass = check(passingCommand, report());
      expect(pass['status'], 'passed');
      expect((pass['files'] as Map).keys, hasLength(3));
      expect(outstanding([fail, pass]), isEmpty);
      expect(failureResolvedBy(fail, [pass]), same(pass));
      // Without the correction the failure stays outstanding.
      expect(outstanding([fail]), hasLength(1));
    });

    test('2. a passing unrelated test resolves nothing', () {
      final other = check(
        'dart run tool/change_aware_tests.dart run --tests test/other_test.dart',
        report(results: {'test/other_test.dart': 'pass'}),
      );
      expect(other['status'], 'passed');
      expect(outstanding([fail, other]), hasLength(1));
    });

    test('3. an exit-code-zero pipeline with no test result is not a pass', () {
      final quiet = check(
        'flutter test test/change_aware_cli_test.dart '
            'test/change_aware_tests_test.dart | tail -3',
        'done',
      );
      expect(quiet['status'], 'unknown');
      expect(outstanding([fail, quiet]), hasLength(1));
    });

    test('4. an incomplete or truncated run resolves nothing', () {
      final partial = check(passingCommand, report(complete: false));
      expect(partial['status'], 'cancelled');
      final cut = check(
        passingCommand,
        report().split('\n').skip(8).join('\n'),
      );
      expect(cut['status'], 'unknown', reason: 'head cut off by tail');
      final unconfirmed = check(
        passingCommand,
        report(
          results: {
            'test/change_aware_cli_test.dart': 'pass',
            'test/change_aware_tests_test.dart': 'unconfirmed',
          },
        ),
      );
      expect(unconfirmed['status'], 'unknown');
      expect(outstanding([fail, partial, cut, unconfirmed]), hasLength(1));
    });

    test('5. a regression after the correction reopens the failure', () {
      final pass = check(passingCommand, report());
      final again = check(
        passingCommand,
        report(
          results: {
            'test/change_aware_cli_test.dart': 'pass',
            'test/change_aware_tests_test.dart': 'fail',
          },
          failed: ['runner completion reports environment changes'],
        ),
      );
      expect(again['status'], 'failed');
      expect(outstanding([fail, pass, again]), hasLength(1));
      expect(outstanding([fail, pass, again]).single, same(again));
      // Only the file that failed must pass again.
      final fixed = check(
        'dart run tool/change_aware_tests.dart run --tests '
        'test/change_aware_tests_test.dart',
        report(results: {'test/change_aware_tests_test.dart': 'pass'}),
      );
      expect(outstanding([fail, pass, again, fixed]), isEmpty);
    });

    test('6-7. compound commands, wrappers and path spellings name the '
        'same tests', () {
      // The project root is /Users/x/proj: the same file spelled relative, with ./ and absolute is one identity.
      const root = '/Users/x/proj';
      final f = check(
        'cd /Users/x/proj && flutter test ./test/a_test.dart 2>&1 | tail -5',
        '00:01 +3 -1: Some tests failed.',
        projectRoot: root,
      );
      final p = check(
        'flutter test /Users/x/proj/test/a_test.dart',
        '00:01 +4: All tests passed!',
        projectRoot: root,
      );
      // The same relative name reached through another directory (cd app) is NOT the project's file.
      final inApp = check(
        'cd app && flutter test ./test/a_test.dart 2>&1 | tail -5',
        '00:01 +3 -1: Some tests failed.',
        projectRoot: root,
      );
      expect(outstanding([inApp, p]), hasLength(1));
      expect(checkKey(f), checkKey(p));
      expect(outstanding([f, p]), isEmpty);
      // A selection by changed source files: the runner's results are the
      // coverage, never "the whole suite" because no test is named.
      final byFiles = check(
        'dart run tool/change_aware_tests.dart run --files lib/x.dart | tail -40',
        report(results: {'test/b_test.dart': 'pass'}),
        projectRoot: root,
      );
      expect(byFiles['status'], 'passed');
      expect(outstanding([f, byFiles]), hasLength(1));
      final covering = check(
        'dart run tool/change_aware_tests.dart run --files lib/x.dart',
        report(results: {'/Users/x/proj/test/a_test.dart': 'pass'}),
        projectRoot: root,
      );
      expect(outstanding([f, covering]), isEmpty);
    });
  });

  group('every consumer, end to end', () {
    late Harness h;
    setUp(() async {
      h = await Harness.create(testCommandPatterns: [changeAware]);
      h.monitor
        ..events = h.events
        ..completions = h.store
        ..automation = h.automation;
      h.autonomy.enable('demo', by: 'test');
    });
    tearDown(() async {
      await h.shutdown();
      h.dispose();
    });

    Future<Execution> replay(
      String name,
      List<(String, String, bool)> calls,
    ) async {
      final out = await h.call('run_claude_task', {
        'assignment':
            'Change-aware cache correction. ${bashRun(h.tp.root.path, name, calls)}',
      });
      final id = out.structured['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      final e = h.manager.get(id)!;
      await h.completion(e);
      return e;
    }

    Future<Map<String, Object?>> pending([String source = 'mcp_event']) =>
        h.tool('get_pending_handoff', {'project': 'demo', 'source': source});

    Future<void> accept(Execution e) async {
      final p = await pending();
      expect(p['action'], 'review', reason: '${p['instructions']}');
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': (p['review_coordination'] as Map)['review_token'],
      });
    }

    test('1, 8, 9, 11, 13. the corrected failure stays in history, is '
        'resolved everywhere, survives a restart, and the accepted review '
        'continues with start_next_cycle', () async {
      final e = await replay('c31', [
        (failingCommand, failingOutput, false),
        (passingCommand, report(), false),
      ]);
      Future<void> agree() async {
        final r = h.store.read(e)!;
        expect((r['errors'] as Map)['active_unresolved'], 0);
        expect((r['errors'] as Map)['corrected_and_verified'], 1);
        expect(r['unresolved_new'], 0);
        expect(r['classifier'], evidenceClassifier);
        final errors = await h.tool('get_error_report', {'execution_id': e.id});
        final items = (errors['errors'] as List).cast<Map>();
        final corrected = items.singleWhere(
          (x) => x['category'] == 'test_failure',
        );
        expect(corrected['classification'], 'corrected_and_verified');
        expect('${corrected['event_id']}', startsWith('ev_'));
        final resolution = corrected['resolution'] as Map;
        expect(resolution['event_id'], isNot(corrected['event_id']));
        expect(
          (resolution['covered'] as Map).keys,
          contains('test/change_aware_tests_test.dart'),
        );
        final tests = await h.tool('get_test_evidence', {'execution_id': e.id});
        expect(tests['outstanding_failures'], isEmpty);
        expect((tests['counts'] as Map)['failed'], 1, reason: 'history kept');
        expect((tests['counts'] as Map)['passed'], 1);
        final pass = (tests['runs'] as List).cast<Map>().singleWhere(
          (x) => x['status'] == 'passed',
        );
        expect(
          (pass['files'] as Map)['test/change_aware_tests_test.dart'],
          'pass',
        );
      }

      await agree();
      await accept(e);
      // Concurrent MCP event handlers observe the same finalized result.
      final both = await Future.wait([pending(), pending()]);
      for (final p in both) {
        expect(p['action'], 'start_next_cycle');
        expect((p['continuation'] as Map)['evidence_conflict'], isNull);
      }
      final status = await h.tool('get_automation_status', {'project': 'demo'});
      expect((status['continuation'] as Map)['authorized'], isTrue);
      expect(
        (status['autonomous_development'] as Map)['next_cycle_blocked_because'],
        isNull,
      );
      await h.restart();
      await agree();
      expect((await pending())['action'], 'start_next_cycle');
    });

    test(
      '10, 12. an accepted review with a genuinely unresolved failure is an '
      'evidence conflict continued by a correction, never by the owner',
      () async {
        final e = await replay('unrelated', [
          (failingCommand, failingOutput, false),
          (
            'dart run tool/change_aware_tests.dart run --tests test/other_test.dart',
            report(results: {'test/other_test.dart': 'pass'}),
            false,
          ),
        ]);
        expect(h.store.read(e)!['unresolved_new'], 1);
        await accept(e);
        final p = await pending();
        expect(p['action'], 'start_correction_cycle');
        final c = (p['continuation'] as Map).cast<String, Object?>();
        expect(c['kind'], 'correction');
        expect(c['evidence_conflict'], contains('1 new unresolved error'));
        expect(p['instructions'], contains('evidence conflict'));
        await expectLater(
          h.call('run_claude_task', {
            'assignment': 'Next cycle, ignoring the failure.',
            'follows_execution_id': e.id,
          }),
          throwsA(
            isA<ToolError>().having(
              (x) => x.message,
              'm',
              contains('verified'),
            ),
          ),
        );
        final out = await h.call('run_claude_task', {
          'assignment': 'Fix the stale environment assertion.',
          'follows_execution_id': e.id,
          'continuation_kind': 'correction',
          'correction_reason': 'test/change_aware_tests_test.dart still fails.',
        });
        await h.manager.waitFor(
          '${out.structured['execution_id']}',
          const Duration(seconds: 30),
        );
        // The accepted review is unchanged.
        expect((h.store.read(e)!['review'] as Map)['status'], 'reviewed');
      },
    );

    test('a record written by an older classifier is reclassified from its '
        'unchanged evidence; previous facts and the review are kept', () async {
      final e = await replay('old', [
        (failingCommand, failingOutput, false),
        (passingCommand, report(), false),
      ]);
      await accept(e);
      final path = '${e.dir}/completion.json';
      final r = (jsonDecode(File(path).readAsStringSync()) as Map)
          .cast<String, Object?>();
      final review = jsonEncode(r['review']);
      final recordedAt = r['recorded_at'];
      // As the deployed Bridge wrote it before this fix.
      File(path).writeAsStringSync(
        jsonEncode({
          ...r,
          'classifier': null,
          'errors': {
            ...(r['errors'] as Map),
            'active_unresolved': 1,
            'corrected_and_verified': 0,
          },
          'unresolved_new': 1,
          'unresolved_items': [
            {
              'key': 'test:x',
              'title': 'test failed',
              'category': 'test_failure',
              'origin': 'new',
            },
          ],
        }),
      );
      expect(
        (await pending())['action'],
        'start_correction_cycle',
        reason: 'stale facts conflict with the accepted review',
      );
      await h.restart();
      final now = h.store.read(e)!;
      expect(now['classifier'], evidenceClassifier);
      expect(now['unresolved_new'], 0);
      expect(jsonEncode(now['review']), review);
      expect(now['recorded_at'], recordedAt);
      final history = (now['reclassifications'] as List).single as Map;
      expect((history['previous'] as Map)['unresolved_new'], 1);
      expect((await pending())['action'], 'start_next_cycle');
      // Idempotent: a second restart changes nothing.
      await h.restart();
      expect(h.store.read(e)!['reclassifications'], hasLength(1));
    });
  });
}
