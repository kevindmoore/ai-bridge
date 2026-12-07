import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_outcomes.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  group('completion monitoring', () {
    test(
      'records each finished execution exactly once and notifies once',
      () async {
        final e = await h.run('Do the work. MODE=edit now please.');
        final r = await h.completion(e);
        expect(r['final_state'], 'completed');
        expect(r['changed_files'], 3);
        expect((r['review'] as Map)['status'], 'not_reviewed');
        expect((r['notification'] as Map)['state'], 'sent');
        expect(h.sent, hasLength(1));
        expect(h.sent.single, contains('Demo Project finished'));
        expect(h.sent.single, contains('3 files changed'));
        expect(h.sent.single, contains('Ready for ChatGPT review'));
        // Nothing from the source or the prompt leaks into the notification.
        expect(h.sent.single, isNot(contains('MODE=edit')));

        // Repeated lifecycle events, reconciliation and a restart: no
        // second record and no second notification.
        final first = File('${e.dir}/completion.json').readAsStringSync();
        await h.store.record(e);
        await h.store.reconcile();
        await h.shutdown();
        await h.boot();
        expect(File('${e.dir}/completion.json').readAsStringSync(), first);
        expect(h.sent, hasLength(1));
      },
    );

    test(
      'an execution that finished while the bridge was down is recorded on start',
      () async {
        await h.shutdown();
        await h.boot(notify: false);
        h.store.dispose(); // Nobody listening: the "bridge" is down.
        final e = await h.run('Quick task while nobody listens.');
        expect(h.store.read(e), isNull);
        await h.shutdown();
        await h.boot();
        final r = await h.completion(e);
        expect(r['final_state'], 'completed');
        expect(h.sent, hasLength(1));
      },
    );

    test('an interrupted delivery is never resent', () async {
      final e = await h.run('Do the work. MODE=edit now please.');
      final r = await h.completion(e);
      File('${e.dir}/completion.json').writeAsStringSync(
        jsonEncode({
          ...r,
          'notification': {'state': 'sending'},
        }),
      );
      await h.shutdown();
      await h.boot();
      expect((h.store.read(e)!['notification'] as Map)['state'], 'unknown');
      expect(h.sent, hasLength(1));
    });

    test(
      'runs that finished before monitoring existed are not awaiting review',
      () async {
        await h.shutdown();
        File('${h.config.stateDir}/completion_monitor.json').deleteSync();
        // Finish a run with no completion monitoring at all.
        h.manager = ExecutionManager(
          h.config,
          pollInterval: const Duration(milliseconds: 100),
        );
        await h.manager.init();
        final e = h.manager.start('demo', 'Historical run before monitoring.');
        await h.manager.waitFor(e.id, const Duration(seconds: 30));
        h.manager.dispose();
        await Future<void>.delayed(const Duration(milliseconds: 20));
        await h.boot();
        final r = await h.completion(h.manager.get(e.id)!);
        expect((r['review'] as Map)['status'], 'not_tracked');
        expect((r['notification'] as Map)['state'], 'not_sent');
        expect(h.store.awaitingReview(null), isEmpty);
        expect(h.sent, isEmpty);
      },
    );

    test('multiple projects keep separate records and review queues', () async {
      final a = await h.run('Do the work. MODE=edit now please.');
      final b = await h.run('Other project work.', project: 'other');
      await h.completion(a);
      await h.completion(b);
      expect(h.store.awaitingReview('demo').map((x) => x['execution_id']), [
        a.id,
      ]);
      expect(h.store.awaitingReview('other').map((x) => x['execution_id']), [
        b.id,
      ]);
      final s = await h.tool('get_execution_summary', {'project': 'other'});
      expect(s['execution_id'], b.id);
      expect(s['project'], 'other');
    });
  });

  group('review tools', () {
    test('events are paged with stable ids and filters', () async {
      final e = await h.runReviewStream();
      expect(e.state, ExecutionState.completed, reason: e.error);
      final p1 = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'limit': 4,
      });
      expect(p1['returned'], 4);
      final cursor = p1['next_after_seq'] as int;
      final p2 = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'after_seq': cursor,
        'limit': 200,
      });
      final ids1 = (p1['events'] as List).map((x) => (x as Map)['id']).toSet();
      final ids2 = (p2['events'] as List).map((x) => (x as Map)['id']).toSet();
      expect(ids1.intersection(ids2), isEmpty);
      expect(p2['next_after_seq'], isNull);
      expect(ids2.last, startsWith('ev_')); // Bridge finalization marker.
      expect((p2['events'] as List).last['kind'], 'lifecycle');

      // A fresh index (bridge restart) yields identical ids.
      await h.shutdown();
      await h.boot();
      final again = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'limit': 4,
      });
      expect(
        (again['events'] as List).map((x) => (x as Map)['id']).toSet(),
        ids1,
      );

      final errors = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'min_severity': 'error',
      });
      for (final ev in (errors['events'] as List).cast<Map>()) {
        expect(ev['severity'], 'error');
      }
      final denied = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'types': ['permission_denial'],
      });
      expect(
        (denied['events'] as List).single['target'],
        'git push origin main',
      );
      // Full output of one event, paged.
      final one = await h.tool('get_execution_events', {
        'execution_id': e.id,
        'event_id': (denied['events'] as List).single['id'],
      });
      expect((one['full_output'] as Map)['text'], contains('has been denied'));
    });

    test(
      'errors are classified from evidence, never from Claude claims',
      () async {
        final e = await h.runReviewStream();
        final r = await h.tool('get_error_report', {'execution_id': e.id});
        final items = (r['errors'] as List).cast<Map>();
        Map byTitle(String part) =>
            items.firstWhere((x) => '${x['title']}'.contains(part));
        expect(
          byTitle('test/a_test.dart')['classification'],
          'corrected_and_verified',
        );
        expect(
          (byTitle('test/a_test.dart')['resolution'] as Map)['event_id'],
          isNotNull,
        );
        expect(byTitle('grep')['classification'], 'unverified');
        expect(byTitle('dart analyze')['classification'], 'active_unresolved');
        expect(byTitle('dart analyze')['category'], 'analyzer_error');
        expect(
          byTitle('git push')['classification'],
          'expected_safety_restriction',
        );
        // The failing tests are all listed in the configured baseline file, but names alone verify nothing: the run stays an
        // unresolved failure and the name match is shown only as an unverified claim.
        expect(byTitle('reports/full.json')['classification'], 'active_unresolved');
        expect(((byTitle('reports/full.json')['evidence'] as Map)['unverified_baseline_claim']), contains('names alone do not verify'));
        final counts = r['counts'] as Map;
        expect(counts['active_unresolved'], 2, reason: 'the analyzer failure and the name-matched test run');
        // Claude says "every test passes"; the bridge still reports the
        // unresolved analyzer failure.
        final summary = await h.tool('get_execution_summary', {
          'execution_id': e.id,
        });
        expect(
          (summary['claude_claims'] as Map)['final_response'],
          contains('Every test passes'),
        );
        expect(
          ((summary['bridge_verified'] as Map)['errors']
              as Map)['active_unresolved'],
          2,
        );
        expect((summary['bridge_verified'] as Map)['remaining_known_issues'], [
          contains('dart analyze lib'),
          contains('reports/full.json'), // the name-matched run is still a remaining issue
        ]);
      },
    );

    test(
      'test evidence: verified outcomes, stack traces, reused reports',
      () async {
        final e = await h.runReviewStream();
        final t = await h.tool('get_test_evidence', {'execution_id': e.id});
        final runs = (t['runs'] as List).cast<Map>();
        final full = runs.firstWhere(
          (x) => '${x['command']}'.contains('full.json'),
        );
        expect(full['status'], 'failed');
        expect(full['basis'], contains('echoed immediately after it ran'));
        expect((full['report'] as Map)['status'], 'failed');
        expect(((full['report'] as Map)['baseline'] as Map)['verified'], true);
        expect(((full['report'] as Map)['baseline'] as Map)['matches'], true);
        final old = runs.firstWhere(
          (x) => '${x['command']}'.contains('old.json'),
        );
        expect((old['report'] as Map)['status'], 'stale');
        expect(old['provenance'], contains('NOT written during this task'));
        expect(old['status'], 'unknown');

        final detail = await h.tool('get_test_evidence', {
          'execution_id': e.id,
          'event_id': full['event_id'],
        });
        final failures = (detail['failures_from_report'] as List).cast<Map>();
        expect(failures.map((f) => f['name']), ['known A', 'known B']);
        expect(failures.first['error'], contains('Expected: 1'));
        expect(failures.first['stack_trace'], contains('a_test.dart:7:5'));
      },
    );

    test('code changes are task-scoped, paged and range-limited', () async {
      File(
        '${h.tp.projectDir}/preexisting.txt',
      ).writeAsStringSync('user wip\n');
      final e = await h.run('Do the work. MODE=edit now please.');
      final files = await h.tool('get_code_changes', {'execution_id': e.id});
      final paths = (files['files'] as List).map((x) => (x as Map)['path']);
      expect(paths, containsAll(['lib.txt', 'new_file.txt', 'STATUS.md']));
      expect(paths, isNot(contains('preexisting.txt')));

      final diff = await h.tool('get_code_changes', {
        'execution_id': e.id,
        'view': 'diff',
        'path': 'lib.txt',
      });
      expect(diff['diff'], contains('+changed by task'));
      expect(diff['diff'], isNot(contains('user wip')));
      await expectLater(
        h.call('get_code_changes', {
          'execution_id': e.id,
          'view': 'diff',
          'path': 'preexisting.txt',
        }),
        throwsA(isA<ToolError>()),
      );

      final before = await h.tool('get_code_changes', {
        'execution_id': e.id,
        'view': 'content',
        'path': 'lib.txt',
        'version': 'before',
      });
      expect(before['content'], 'original\n');
      final after = await h.tool('get_code_changes', {
        'execution_id': e.id,
        'view': 'content',
        'path': 'lib.txt',
        'start_line': 2,
        'end_line': 2,
      });
      expect(after['content'], 'changed by task\n');
      final created = await h.tool('get_code_changes', {
        'execution_id': e.id,
        'view': 'content',
        'path': 'new_file.txt',
        'version': 'before',
      });
      expect(created['exists'], false);
    });

    test(
      'project files: ranges and symbols, never secrets or outside paths',
      () async {
        final root = h.tp.projectDir;
        File('$root/src.dart').writeAsStringSync(
          'import "x";\n\nclass Widget {\n  int a = 1;\n  void build() {\n    a++;\n  }\n}\n\nint helper() => 3;\n',
        );
        File(
          '$root/.env',
        ).writeAsStringSync('API_KEY=sk-ant-abcdefghijklmnop\n');
        File('$root/.gitignore').writeAsStringSync('local.txt\n');
        File('$root/local.txt').writeAsStringSync('ignored\n');
        File('$root/bin.dat').writeAsBytesSync([1, 0, 2, 3]);
        Link('$root/escape.txt').createSync('/etc/hosts');
        Link('$root/innocent.txt').createSync('$root/.env');

        final range = await h.tool('get_project_file', {
          'path': 'src.dart',
          'start_line': 3,
          'end_line': 4,
        });
        expect(range['content'], 'class Widget {\n  int a = 1;\n');
        final cls = await h.tool('get_project_file', {
          'path': 'src.dart',
          'symbol': 'Widget',
        });
        expect(cls['start_line'], 3);
        expect(cls['end_line'], 8);
        final fn = await h.tool('get_project_file', {
          'path': 'src.dart',
          'symbol': 'helper',
        });
        expect(fn['content'], 'int helper() => 3;\n');
        final found = await h.tool('get_project_file', {
          'path': 'src.dart',
          'find': 'a++',
        });
        expect((found['matches'] as List).single['line'], 6);
        final listing = await h.tool('get_project_file', {'path': '.'});
        final names = (listing['entries'] as List).map(
          (x) => (x as Map)['name'],
        );
        expect(names, contains('src.dart'));
        expect(names, isNot(contains('.env')));
        expect(names, isNot(contains('local.txt')));
        expect(names, isNot(contains('.git')));

        for (final bad in [
          '.env',
          'innocent.txt',
          'escape.txt',
          '../outside.txt',
          '/etc/hosts',
          'local.txt',
          'bin.dat',
          '.git/config',
        ]) {
          await expectLater(
            h.call('get_project_file', {'path': bad}),
            throwsA(isA<ToolError>()),
            reason: bad,
          );
        }
      },
    );

    test('review evidence answers the questions without a verdict', () async {
      final e = await h.runReviewStream();
      final r = await h.tool('get_review_evidence', {'execution_id': e.id});
      expect(r['principle'], contains('does not judge'));
      expect(
        r.keys,
        containsAll([
          '1_what_changed',
          '7_not_tested',
          '10_ready_for_technical_review',
        ]),
      );
      expect(
        ((r['5_what_failed'] as List).cast<Map>()).map(
          (x) => x['classification'],
        ),
        containsAll(['active_unresolved']),
      );
      final ready = r['10_ready_for_technical_review'] as Map;
      expect(ready['evidence_complete'], true);
      expect(ready['unresolved_errors'], 2);
      expect(jsonEncode(r), isNot(contains('approved')));
    });
  });

  group('review status and batches', () {
    test(
      'set_review_status records the decision and ends awaiting review',
      () async {
        final e = await h.run('Do the work. MODE=edit now please.');
        await h.completion(e);
        expect(h.store.awaitingReview('demo'), hasLength(1));
        await h.call('set_review_status', {
          'execution_id': e.id,
          'status': 'needs_correction',
          'note': 'Fix the analyzer warning.',
          'acceptance_met': false,
        });
        final rv = h.store.reviewOf(e);
        expect(rv['status'], 'needs_correction');
        expect(rv['note'], 'Fix the analyzer warning.');
        expect(h.store.awaitingReview('demo'), isEmpty);
        // Reading evidence is noted as a review request (no content stored).
        await h.call('get_review_evidence', {'execution_id': e.id});
        expect(((h.store.read(e)!['review_requests']) as Map)['count'], 1);
      },
    );

    test('without a batch, run_claude_task behaves as before', () async {
      final out = await h.call('run_claude_task', {
        'assignment': 'A normal task with no batch approved for it.',
      });
      expect(out.structured['state'], isNotNull);
      final e = h.manager.get(out.structured['execution_id'] as String)!;
      expect(e.deadlineMinutes, 90);
      await h.manager.waitFor(e.id, const Duration(seconds: 30));
    });

    test(
      'a batch needs a review between cycles and stops when told to',
      () async {
        h.batches.start('demo', maxCycles: 2, cycleMinutes: 30);
        Future<String> launch(String text) async {
          final out = await h.call('run_claude_task', {'assignment': text});
          final id = out.structured['execution_id'] as String;
          await h.manager.waitFor(id, const Duration(seconds: 30));
          await h.completion(h.manager.get(id)!);
          return id;
        }

        final first = await launch('Cycle one of the approved batch, please.');
        expect(h.manager.get(first)!.deadlineMinutes, 30);
        // Not reviewed yet: the next cycle is refused.
        await expectLater(
          h.call('run_claude_task', {
            'assignment': 'Cycle two before any review.',
          }),
          throwsA(
            isA<ToolError>().having(
              (e) => e.message,
              'message',
              contains('has not reviewed'),
            ),
          ),
        );
        await h.call('set_review_status', {
          'execution_id': first,
          'status': 'reviewed',
        });
        final second = await launch('Cycle two after the review, please.');
        await h.call('set_review_status', {
          'execution_id': second,
          'status': 'reviewed',
        });
        await expectLater(
          h.call('run_claude_task', {
            'assignment': 'Cycle three exceeds the batch.',
          }),
          throwsA(
            isA<ToolError>().having(
              (e) => e.message,
              'message',
              contains('All 2 approved cycles'),
            ),
          ),
        );
        expect(h.batches.read('demo')!.status, 'complete');

        // A stop condition recorded by ChatGPT stops a new batch.
        h.batches.start('demo', maxCycles: 3);
        final third = await launch('Cycle in a new batch, please run it.');
        await h.call('set_review_status', {
          'execution_id': third,
          'status': 'reviewed',
          'architecture_concerns': true,
        });
        await expectLater(
          h.call('run_claude_task', {
            'assignment': 'Should be stopped by the concern.',
          }),
          throwsA(
            isA<ToolError>().having(
              (e) => e.message,
              'message',
              contains('architecture concerns'),
            ),
          ),
        );
        h.batches.end('demo');
        // The owner's Start Task path is an independent task. A bare run_claude_task would chain to the latest finished
        // execution and, under manual authority, need an approved proposal.
        final free = await h.tools.runOwnerTask({
          'project': 'demo',
          'assignment': 'After the user ended the batch, normal mode again.',
        });
        await h.manager.waitFor(
          free.structured['execution_id'] as String,
          const Duration(seconds: 30),
        );
      },
    );

    test('a batch corrects unresolved errors instead of stopping', () async {
      h.batches.start('demo');
      final out = await h.call('run_claude_task', {
        'assignment': 'Failing cycle. MODE=fail please.',
      });
      final id = out.structured['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.completion(h.manager.get(id)!);
      await h.call('set_review_status', {
        'execution_id': id,
        'status': 'needs_correction',
      });
      final fix = await h.call('run_claude_task', {
        'assignment': 'Corrective cycle that fixes the failure.',
        'continuation_kind': 'correction',
        'correction_reason': 'the failing test reported by the first cycle',
      });
      final next = fix.structured['execution_id'] as String;
      expect(h.manager.get(next)!.followsExecutionId, id);
      expect(h.batches.read('demo')!.status, 'active');
    });
  });

  test('tool contracts: originals unchanged, new tools read-only', () {
    final defs = {for (final d in h.tools.definitions()) d['name']: d};
    expect(
      defs.keys,
      containsAll([
        'get_project_status',
        'get_project_context',
        'run_claude_task',
        'get_task_result',
        'stop_claude_task',
        ...ReviewTools.names,
      ]),
    );
    final run = defs['run_claude_task']!['inputSchema'] as Map;
    // The original properties keep their order; later optional ones (proposal_id, hypothesis_id ...)
    // were added without changing existing calls.
    expect((run['properties'] as Map).keys, containsAllInOrder([
      'project',
      'assignment',
      'session',
      'allow_repeat',
      // Added as optional; existing calls are unaffected.
      'follows_execution_id',
      'objective',
      'acceptance_criteria',
      'continuation_kind',
      'correction_reason',
      'tests_to_rerun',
      'protected_operations_excluded',
      // Optional operation-scoped authorization declarations.
      'protected_operations',
      'owner_authorization_id',
      'protected_target',
      'depends_on_decisions',
      'independent_of_decisions',
      'shown_to_user',
      // Optional engineering milestone identity (Cycle N).
      'milestone_number',
      'milestone_name',
      // Optional engineering milestones for the dashboard.
      'milestones',
    ]));
    // `assignment` is still accepted exactly as before; the exact-proposal path may name `proposal_id` instead.
    expect(run['required'], isNull);
    expect(run['anyOf'], [
      {'required': ['assignment']},
      {'required': ['proposal_id']},
    ]);
    expect((run['properties'] as Map).keys, containsAll(['proposal_id', 'hypothesis_id']));
    for (final name in ReviewTools.names) {
      final a = defs[name]!['annotations'] as Map;
      expect(a['destructiveHint'], false, reason: name);
      expect(
        a['readOnlyHint'],
        !const {
          'set_review_status',
          'record_owner_report',
          'amend_review_architecture_hold',
          'reconcile_execution_evidence',
          'explain_evidence',
          'record_blocker_investigation',
          'reconcile_approval_authorization',
        }.contains(name),
        reason: name,
      );
      expect(a['openWorldHint'], false, reason: name);
    }
  });

  group('echoed exit status', () {
    test('accepts only a plain tool right before the echo', () {
      String? status(String kind, String cmd, String out) =>
          echoedExitStatus(kind, cmd, out)?.status;
      expect(
        status(
          'analyze',
          r'dart analyze lib > /dev/null; echo "exit $?"',
          'exit 0',
        ),
        'passed',
      );
      expect(
        status(
          'test',
          r'time flutter test > /tmp/x 2>&1; echo "test exit $?"; grep x /tmp/x',
          'test exit 1',
        ),
        'failed',
      );
      expect(
        status(
          'analyze',
          r'sed -i x a && dart analyze a; echo "exit $?"',
          'exit 0',
        ),
        'passed',
      );
      // In an && chain a failure may belong to the first command.
      expect(
        status(
          'analyze',
          r'sed -i x a && dart analyze a; echo "exit $?"',
          'exit 1',
        ),
        isNull,
      );
      expect(
        status('test', r'flutter test | tail -3; echo "exit $?"', 'exit 0'),
        isNull,
      );
      expect(
        status(
          'analyze',
          r'dart analyze lib; grep foo bar; echo "exit $?"',
          'exit 0',
        ),
        isNull,
      );
      expect(
        status('test', r'flutter test; echo "exit $?"', 'nothing echoed'),
        isNull,
      );
    });
  });
}
