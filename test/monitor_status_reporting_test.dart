import 'package:test/test.dart';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/delivery_status.dart';
import 'support_review.dart';

void main() {
  test(
    'event receipt and recorded owner report leave push delivery unknown',
    () {
      final d = deliveryStatus(
        finishedAt: '2026-11-01T15:00:00Z',
        evidenceAt: '2026-11-01T15:01:00Z',
        event: null,
        handoff: null,
        claim: null,
        record: {
          'review': {'status': 'reviewed', 'acceptance_met': false},
          'owner_report': {'summary': 'Reported in the Work chat.'},
          'notification': {'state': 'sent', 'channel': 'macOS'},
        },
        successorId: null,
        successorAt: null,
        nextBlocker: 'review disposition',
        cloud: null,
        mcp: {
          'deliveries': {
            'sub': {'state': 'delivered', 'last_status': 202},
          },
        },
      );
      expect(d['platform_push_delivery'], 'unknown');
      final stages = (d['stages'] as List).cast<Map>();
      expect(
        stages.singleWhere((s) => s['id'] == 'owner')['label'],
        'Local macOS notification request',
      );
      expect((d['notification'] as Map)['confirmed'], false);
      expect(d['note'], contains('Only execution.completed'));
    },
  );
  test(
    'authoritative summary distinguishes queued from a running process',
    () async {
      final h = await Harness.create();
      addTearDown(() async {
        await h.shutdown();
        h.dispose();
      });
      final e = await h.run('Disposable reporting fixture');
      await h.completion(e);
      h.monitor.completions = h.store;
      expect(
        (projectIntegration(h.monitor, 'demo')['health'] as Map)['publication'],
        'not_recorded',
      );
      final summaries = ProjectSummaries(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
      );
      for (final state in [ExecutionState.queued, ExecutionState.running]) {
        e.state = state;
        final s = summaries.summary('demo');
        expect(
          s['headline'],
          '${state == ExecutionState.queued ? 'Queued' : 'Running'} ${e.id}',
        );
        expect(
          s['owner_report'],
          contains(
            state == ExecutionState.queued
                ? 'Queued (process not started)'
                : 'Running:',
          ),
        );
      }
      e.state = ExecutionState.completed;
    },
  );
  test(
    'recorded scoped owner outcome supplies the exact delivery blocker without stopping unrelated work',
    () async {
      final h = await Harness.create();
      addTearDown(() async {
        await h.shutdown();
        h.dispose();
      });
      final e = await h.run('Disposable scoped owner outcome fixture');
      await h.completion(e);
      final d = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Publish only the fixture production output.',
        'decision_blocks': ['production_deployment'],
      });
      h.autonomy.enable(
        'demo',
        by: 'Explicit disposable fixture owner',
        objective: 'Diagnose fixture output',
        scope: 'Routine fixture diagnosis only; protected operations excluded.',
        fromExecution: e.id,
      );
      expect(h.automation.continuation.evaluate('demo')!.block, isNull);
      const reason =
          'The selected next direction needs the existing scoped owner decision; unrelated routine work remains permitted.';
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'The complete fixture milestone was reviewed; its protected next direction awaits the owner.',
        'next_action': 'blocked',
        'next_action_reason': reason,
        'expected_review_at': h.store.reviewOf(e)['at'],
        'decision_id': d['decision_id'],
      });
      h.monitor
        ..automation = h.automation
        ..completions = h.store;
      final delivery = deliveryFor(h.monitor, e)!;
      expect(delivery['blocker'], reason);
      expect(
        (delivery['stages'] as List).cast<Map>().singleWhere(
          (s) => s['id'] == 'next',
        )['state'],
        'owner_judgment',
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
  test(
    'completion handoff includes current review, exact proposal/blocker and actual successor state',
    () async {
      final h = await Harness.create();
      addTearDown(() async {
        await h.shutdown();
        h.dispose();
      });
      final e = await h.run('Disposable review reporting fixture');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'note': 'Independent fixture review of the retained execution.',
      });
      final next = await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': e.id,
        'objective': 'Diagnose the exact saved fixture',
        'assignment':
            'Inspect the complete retained fixture evidence and document a focused result.',
        'acceptance_criteria':
            'Retained evidence remains intact and the focused diagnosis is complete.',
        'continuation_kind': 'next',
      });
      final d = await h.tool('get_completion_event', {'execution_id': e.id});
      expect((d['review'] as Map)['at'], h.store.reviewOf(e)['at']);
      expect(
        (d['proposed_assignment'] as Map)['proposal_id'],
        next['proposal_id'],
      );
      expect((d['observed_launch'] as Map)['state'], 'none');
      expect(
        ((d['next'] as Map)['continuation'] as Map)['blocked_by'],
        'assignment_approval',
      );
      expect((d['reporting'] as Map)['platform_push_delivery'], 'unknown');
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
}
