import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
  late Harness h;
  late ContinuationReconciler rec;
  setUp(() async {
    h = await Harness.create(testCommandPatterns: [r'sh test/check\.sh']);
    Directory('${h.tp.projectDir}/app').createSync();
    Directory('${h.tp.projectDir}/test').createSync();
    File(
      '${h.tp.projectDir}/app/greet.sh',
    ).writeAsStringSync('printf \'Hello, %s!\\n\' "\$1"\n');
    File('${h.tp.projectDir}/test/check.sh').writeAsStringSync(
      'sh app/greet.sh Owner | grep -q "Hello, Owner!" && echo "All tests passed!"\n',
    );
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async =>
          '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!
      ..reconciler = rec
      ..summaries = ProjectSummaries(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        reconciler: rec,
      );
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });
  Future<Execution> rejected({
    String mode = 'reject_experiment',
    List<String>? issues,
  }) async {
    final e = await h.run(
      'Evaluate one substantial disposable hypothesis against its predeclared gate and restore a rejected candidate. MODE=$mode',
    );
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note':
          'Independent investigation valid, candidate rejected against the predeclared gate; no product improvement retained.',
      'open_issues': ?issues,
    });
    return e;
  }

  Future<Map<String, Object?>> disposition(
    Execution e, {
    String id = 'rejected-heading-hypothesis',
    String preserved = 'reverted',
  }) => h.tool('record_owner_report', {
    'execution_id': e.id,
    'summary':
        'Independently verified candidate rejection, unchanged production baseline and passing restored-baseline tests.',
    'engineering_outcome': 'valid_rejected_experiment',
    'expected_review_at': h.store.reviewOf(e)['at'],
    'hypothesis_id': id,
    'candidate_disposition': preserved,
  });
  void grant(Execution e) {
    h.autonomy.enable(
      'demo',
      by: 'Explicit disposable fixture owner',
      objective: 'Improve the fixture greeting behavior',
      scope:
          'Routine greeting investigation and implementation only; independently review every candidate and exclude protected operations.',
      fromExecution: e.id,
    );
  }

  Future<Map<String, Object?>> plan(
    Execution e, {
    String? hypothesis = 'different-evidence-backed-hypothesis',
    bool auto = true,
    String? text,
  }) => h.tool('propose_next_assignment', {
    'project': 'demo',
    'follows_execution_id': e.id,
    'assignment':
        text ??
        'Implement and verify a different evidence-backed greeting mechanism, preserving its baseline and focused controls. MODE=greet',
    'objective': 'Complete the different greeting milestone',
    'acceptance_criteria':
        'Greeting checks pass, no baseline safety gate is weakened.',
    'starts_automatically': auto,
    'hypothesis_id': ?hypothesis,
  });

  test(
    'append-only rejected experiment becomes eligible next work without false acceptance',
    () async {
      final e = await rejected();
      final original = Map.of(h.store.read(e)!['review'] as Map);
      grant(e);
      expect(rec.assess('demo')['state'], 'awaiting_next_action');
      final status = await disposition(e);
      expect(status['engineering_outcome'], 'valid_rejected_experiment');
      expect(h.store.read(e)!['review'], original);
      expect(h.store.reviewOf(e)['acceptance_met'], false);
      expect(h.autonomy.gate('demo', e.id), isNull);
      expect(h.autonomy.kindFor(e), 'next');
      expect(rec.assess('demo')['state'], 'awaiting_next_action');
      final p = await plan(e);
      await Future.wait([rec.reconcile('demo'), rec.reconcile('demo')]);
      final successors = h.manager
          .recent('demo')
          .where((x) => x.followsExecutionId == e.id)
          .toList();
      expect(successors, hasLength(1));
      expect(
        successors.single.continuation!['hypothesis_id'],
        'different-evidence-backed-hypothesis',
      );
      final duplicate = await h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': p['proposal_id'],
      });
      expect(duplicate.structured['execution_id'], successors.single.id);
      await h.manager.waitFor(
        successors.single.id,
        const Duration(seconds: 30),
      );
    },
  );

  test(
    'historical unmet acceptance stays unchanged and unclassified in batch and autonomy',
    () async {
      h.batches.start('demo', maxCycles: 3);
      final e = await rejected();
      h.batches.addCycle(h.batches.active('demo')!, e.id);
      final original = jsonEncode(h.store.read(e)!['review']);
      expect(
        h.automation.continuation.evaluate('demo')!.block,
        isNull,
      );
      expect(
        (await h.tool('get_pending_handoff', {
          'project': 'demo',
          'source': 'mcp_event',
        }))['action'],
        'start_next_cycle',
      );
      expect(
        h.batches.peekBlocker(h.batches.active('demo')!),
        isNull,
      );
      expect(jsonEncode(h.store.read(e)!['review']), original);
      await disposition(e);
      expect(h.automation.continuation.evaluate('demo')!.authorized, true);
      expect(
        (await h.tool('get_pending_handoff', {
          'project': 'demo',
          'source': 'mcp_event',
        }))['action'],
        'start_next_cycle',
      );
    },
  );

  test(
    'retained production changes cannot masquerade as rejected experiments',
    () async {
      final e = await rejected(mode: 'greet');
      expect(
        (h.store.read(e)!['change_scope'] as Map)['production_changed'],
        true,
      );
      await expectLater(disposition(e), throwsA(isA<ToolError>()));
      expect(h.store.read(e)!['review_disposition'], isNull);
    },
  );

  test(
    'missing evidence and failed or unverified checks cannot be relabeled',
    () async {
      final e = await rejected();
      final path = File('${e.dir}/completion.json');
      final original = path.readAsStringSync();
      for (final field in [
        'checks_failed',
        'checks_unknown',
        'unverified',
        'unresolved_new',
      ]) {
        final r = jsonDecode(original) as Map;
        if (field == 'unverified') {
          (r['errors'] as Map)[field] = 1;
        } else if (field == 'unresolved_new') {
          r[field] = 1;
        } else {
          (r['verification'] as Map)[field] = 1;
        }
        path.writeAsStringSync(jsonEncode(r));
        await expectLater(disposition(e), throwsA(isA<ToolError>()));
      }
      path.writeAsStringSync(original);
      final evidence = File(e.diffPath);
      evidence.renameSync('${e.diffPath}.held');
      try {
        await expectLater(disposition(e), throwsA(isA<ToolError>()));
      } finally {
        File('${e.diffPath}.held').renameSync(e.diffPath);
      }
      expect(h.store.read(e)!['review_disposition'], isNull);
    },
  );

  test(
    'same rejected hypothesis or assignment cannot automatically repeat; routine work without an id gets a Bridge id (2026-11-23)',
    () async {
      final e = await rejected();
      grant(e);
      await disposition(e);
      await expectLater(
        plan(e, hypothesis: 'rejected-heading-hypothesis'),
        throwsA(isA<ToolError>()),
      );
      // Owner rule 2026-11-23: a proposal that declares no experiment needs no invented hypothesis_id.
      final routine = await plan(e, hypothesis: null);
      expect('${routine['hypothesis_id']}', startsWith('auto-'));
      expect(routine['hypothesis_id'], isNot('rejected-heading-hypothesis'));
      await expectLater(
        plan(e, text: File(e.promptPath).readAsStringSync()),
        throwsA(isA<ToolError>()),
      );
      expect(h.manager.recent('demo'), hasLength(1));
      expect(h.automation.stateOf('demo'), 'enabled');
    },
  );

  test(
    'legacy full-field launches preserve exact durable hypothesis identity',
    () async {
      final e = await rejected();
      grant(e);
      await disposition(e);
      final p = await plan(e);
      final args = h.automation.proposalArguments(
        'demo',
        p['proposal_id'] as String,
      )..remove('proposal_id');
      await expectLater(
        h.tools.call('run_claude_task', Map.of(args)..remove('hypothesis_id')),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        h.tools.call(
          'run_claude_task',
          Map.of(args)..['hypothesis_id'] = 'changed-by-caller',
        ),
        throwsA(isA<ToolError>()),
      );
      final started = await h.tools.call('run_claude_task', args);
      final next = h.manager.get(started.structured['execution_id'] as String)!;
      expect(next.continuation!['hypothesis_id'], args['hypothesis_id']);
      await h.manager.waitFor(next.id, const Duration(seconds: 30));
    },
  );

  test(
    'disposition CAS preserves historical review, refuses stale versions and false terminal claims',
    () async {
      final e = await rejected();
      final original = Map.of(h.store.read(e)!['review'] as Map);
      await expectLater(
        h.tool('record_owner_report', {
          'execution_id': e.id,
          'summary':
              'Complete rejected experiment report with retained evidence.',
          'engineering_outcome': 'valid_rejected_experiment',
          'hypothesis_id': 'h0',
          'candidate_disposition': 'reverted',
          'expected_review_at': 'stale',
        }),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        h.tool('record_owner_report', {
          'execution_id': e.id,
          'summary':
              'Complete rejected experiment report with retained evidence.',
          'engineering_outcome': 'valid_rejected_experiment',
          'hypothesis_id': 'h0',
          'candidate_disposition': 'reverted',
          'expected_review_at': original['at'],
          'next_action': 'goal_completed',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.read(e)!['review_disposition'], isNull);
      await disposition(e);
      await disposition(e);
      await expectLater(
        disposition(e, id: 'renamed-hypothesis'),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.read(e)!['review'], original);
    },
  );

  for (final control in ['pause', 'stop']) {
    test(
      '$control prevents a successor without cancelling the reviewed experiment',
      () async {
        final e = await rejected();
        grant(e);
        await disposition(e);
        await plan(e);
        if (control == 'pause') {
          h.automation.pause('demo', by: 'fixture owner');
        } else {
          await h.automation.stop('demo', by: 'fixture owner');
        }
        await rec.reconcile('demo');
        expect(h.manager.recent('demo'), hasLength(1));
        expect(h.manager.get(e.id)!.state, ExecutionState.completed);
        expect(
          rec.assess('demo')['state'],
          control == 'pause' ? 'paused' : 'stopped',
        );
      },
    );
  }

  test(
    'owner cancellation and cross-project identity cannot be relabeled as research',
    () async {
      final e = h.manager.start(
        'demo',
        'Disposable cancellation fixture MODE=sleep',
      );
      while (e.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await h.manager.stop(e.id);
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': false,
      });
      await expectLater(disposition(e), throwsA(isA<ToolError>()));
      await expectLater(
        h.tools.call('record_owner_report', {
          'project': 'other',
          'execution_id': e.id,
          'summary': 'An unrelated project must not classify this research.',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.manager.get(e.id)!.cancelRequested, true);
      expect(h.manager.recent('other'), isEmpty);
    },
  );
  for (final fullFields in [false, true]) {
    for (final changeReview in [true, false]) {
      test(
        'queued ${fullFields ? 'full-field' : 'proposal-id'} successor holds across restart on ${changeReview ? 'review' : 'evidence'} changes',
        () async {
          final e = await rejected();
          grant(e);
          await disposition(e);
          final p = await plan(e);
          var calls = 0;
          h.manager.launchGate = (project) =>
              ++calls == 1 ? null : 'Disposable fixture holds before spawn.';
          final launch = h.automation.proposalArguments(
            'demo',
            p['proposal_id'] as String,
          );
          if (fullFields) {
            launch.remove('proposal_id');
          }
          final result = await h.tools.call('run_claude_task', launch);
          final queued = h.manager.get(
            result.structured['execution_id'] as String,
          )!;
          expect(
            (queued.continuation!['proposal']
                as Map)['review_evidence_identity'],
            isNotNull,
          );
          while (queued.heldReason == null) {
            expect(queued.pid, isNull);
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          if (changeReview) {
            await h.call('set_review_status', {
              'execution_id': e.id,
              'status': 'needs_correction',
              'acceptance_met': false,
              'open_issues': [
                'A newly independently observed engineering defect requires correction.',
              ],
            });
          } else {
            final path = File('${e.dir}/completion.json');
            final record = jsonDecode(path.readAsStringSync()) as Map;
            (record['verification'] as Map)['checks_failed'] = 1;
            record['unresolved_new'] = 1;
            path.writeAsStringSync(jsonEncode(record));
          }
          h.manager.launchGate = h.automation.blocker;
          await h.automation.resume(
            'demo',
            by: 'fixture owner',
            userRequest:
                'Recheck the queued fixture proposal against current independent evidence.',
          );
          for (
            var i = 0;
            i < 100 && !'${queued.heldReason}'.contains('predecessor review');
            i++
          ) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
          }
          expect(queued.heldReason, contains('predecessor review'));
          expect(queued.pid, isNull);
          rec.dispose();
          await h.restart();
          expect(h.manager.get(queued.id)!.pid, isNull);
          expect(h.manager.get(queued.id)!.state, ExecutionState.queued);
          expect(h.manager.recent('demo'), hasLength(2));
        },
      );
    }
  }

  test(
    'independently recorded open defects cannot become successful research',
    () async {
      final e = await rejected(
        issues: [
          'The retained validation evidence is incomplete and must be corrected.',
        ],
      );
      await expectLater(disposition(e), throwsA(isA<ToolError>()));
      expect(h.store.read(e)!['review_disposition'], isNull);
    },
  );

  test(
    'historical disposition leaves a newer unrelated execution and authority untouched',
    () async {
      final e = await rejected();
      final review = Map.of(h.store.read(e)!['review'] as Map);
      final unrelated = h.manager.start(
        'demo',
        'Explicit independent owner fixture work MODE=sleep',
      );
      while (unrelated.pid == null) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await disposition(e);
      expect(h.store.read(e)!['review'], review);
      expect(unrelated.cancelRequested, false);
      expect(isActive(unrelated.state), true);
      expect(h.autonomy.enabled('demo'), false);
      expect(h.manager.recent('demo'), hasLength(2));
      expect(unrelated.followsExecutionId, isNull);
    },
  );

  test(
    'owner-finite investigation budget completes after valid rejection without a false product success',
    () async {
      h.batches.start('demo', maxCycles: 1);
      final e = await rejected();
      h.batches.addCycle(h.batches.active('demo')!, e.id);
      await disposition(e);
      await rec.reconcile('demo');
      expect(h.batches.read('demo')!.status, 'complete');
      expect(rec.assess('demo')['state'], 'stopped');
      expect(
        (h.tools.review!.summaries!.summary('demo')['automation']
            as Map)['cycle_state'],
        'stopped',
      );
      expect(h.store.reviewOf(e)['acceptance_met'], false);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'valid research never authorizes a protected dependent next operation',
    () async {
      final e = await rejected();
      grant(e);
      final d = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': false,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Deploy the protected fixture release.',
        'decision_blocks': ['production_deployment'],
      });
      await disposition(e);
      await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': e.id,
        'assignment':
            'Prepare the next substantial fixture milestone and its protected deployment only after the exact owner decision.',
        'objective': 'Prepare protected fixture milestone',
        'acceptance_criteria':
            'Owner scope and all fixture checks are verified.',
        'starts_automatically': true,
        'hypothesis_id': 'different-protected-fixture',
        'protected_operations': ['production_deployment'],
        'protected_target': 'fixture-production',
        'depends_on_decisions': [d['decision_id']],
      });
      await rec.reconcile('demo');
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      expect(h.manager.recent('demo'), hasLength(1));
      expect(h.decisions.open('demo'), isNotEmpty);
    },
  );
}
