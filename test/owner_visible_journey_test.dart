import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/delivery_status.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// The owner-visible completion journey in isolated state, stage by stage:
/// execution completion -> event -> fetch -> review -> disposition -> owner
/// report -> successor. Nothing here proves a ChatGPT message, a read receipt
/// or a push: the Bridge cannot observe those, and the tests pin that it says so.
void main() {
  late Harness h;
  late ContinuationReconciler rec;
  void wire() => h.monitor
    ..automation = h.automation
    ..completions = h.store
    ..approvals = OwnerDecisionCenter(h.decisions);
  setUp(() async {
    h = await Harness.create();
    wire();
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async =>
          '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!.reconciler = rec;
    h.tools.review!.summaries = ProjectSummaries(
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

  Map<String, String> stages(Execution e) => {
    for (final s in (deliveryFor(h.monitor, e)!['stages'] as List).cast<Map>())
      '${s['id']}': '${s['state']}',
  };
  Future<Execution> finished() async {
    final e = await h.run(
      'Substantial disposable engineering milestone MODE=edit',
    );
    await h.completion(e);
    return e;
  }

  Future<Map> review(
    Execution e, {
    bool decision = false,
  }) async => (await h.call('set_review_status', {
    'execution_id': e.id,
    'status': 'reviewed',
    'acceptance_met': true,
    'note':
        'Independent review: the verified evidence supports the stated result.',
    if (decision) ...{
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation': 'Decide whether to run the diagnostic or defer it.',
    },
  })).structured;

  test(
    'every stage is reported separately and none is claimed beyond what the Bridge observed',
    () async {
      final e = await finished();
      var s = stages(e);
      expect(s['completed'], 'done');
      expect(
        s['published'],
        'none',
        reason: 'no event subscription in this isolated state',
      );
      expect(s['fetched'], 'none');
      expect(s['review'], 'pending');
      expect(s['work_report'], 'none');
      await h.tool('get_completion_event', {
        'execution_id': e.id,
        'project': 'demo',
      });
      s = stages(e);
      expect(s['fetched'], isIn(['none', 'done']));
      expect(
        s['review'],
        'pending',
        reason: 'fetching evidence is not a review',
      );
      await review(e);
      s = stages(e);
      expect(s['review'], 'accepted');
      expect(
        s['work_report'],
        'none',
        reason: 'a review is not a report to the owner',
      );
      final status = deliveryFor(h.monitor, e)!;
      expect(status['platform_push_delivery'], 'unknown');
      final limits = (status['capability_limits'] as List).join(' ');
      for (final part in [
        'webhook',
        'cannot see a message',
        'push',
        'acknowledgement',
        'saved response instructions',
      ]) {
        expect(limits, contains(part));
      }
      expect(
        '${status['note']}',
        contains('platform push delivery is unknown'),
      );
    },
  );

  test(
    'a recorded blocked disposition gives one consistent explanation, never start_next_cycle',
    () async {
      final e = await finished();
      final r = await review(e, decision: true);
      h.autonomy.enable(
        'demo',
        by: 'fixture owner',
        objective: 'Complete the fixture effort',
        scope: 'Implement the fixture only; no protected operations.',
        fromExecution: e.id,
      );
      final decisionId = h.decisions.forExecution(e).single['id'] as String;
      expect(r['decision_id'] ?? decisionId, decisionId);
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'Posted the review and the owner decision request in the conversation.',
        'next_action': 'blocked',
        'next_action_reason':
            'Waiting for the owner decision on the diagnostic run.',
        'expected_review_at': h.store.reviewOf(e)['at'],
        'decision_id': decisionId,
      });
      final handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect((handoff['post_review'] as Map)['state'], 'waiting_for_owner');
      expect(handoff['action'], 'needs_user');
      expect('${handoff['instructions']}', contains('waiting_for_owner'));
      expect('${handoff['instructions']}', contains(decisionId));
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      final got = await h.tool('get_project_summary', {'project': 'demo'});
      final summary = (got['project_summary'] ?? got) as Map;
      expect(
        (summary['automation'] as Map)['cycle_state'],
        'waiting_for_owner_approval',
      );
      expect(
        h.manager.recent('demo'),
        hasLength(1),
        reason: 'no successor was offered or launched',
      );
    },
  );

  test(
    'a failed report is distinguishable, leaves the review untouched, survives restart and is recoverable',
    () async {
      final e = await finished();
      await review(e);
      final reviewBefore = h.store.reviewOf(e)['at'];
      var handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect((handoff['owner_report'] as Map)['state'], 'pending');
      expect('${handoff['instructions']}', contains('self-contained'));

      final failed = await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Intended report: the review accepted the milestone.',
        'report_status': 'failed',
        'failure_reason':
            'The conversation rejected the message with an error.',
      });
      expect(failed['report_state'], 'failed');
      expect(
        h.store.read(e)!['owner_report'],
        isNull,
        reason: 'a failed attempt is never recorded as a report',
      );
      expect(stages(e)['work_report'], 'failed');
      handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect((handoff['owner_report'] as Map)['state'], 'failed');
      expect((handoff['owner_report'] as Map)['failed_attempts'], 1);
      expect(
        '${handoff['instructions']}',
        contains('never reruns or rereviews'),
      );

      await h.restart();
      wire();
      expect(
        (h.store.read(e)!['owner_report_failures'] as List),
        hasLength(1),
        reason: 'durable across a restart',
      );
      // Recovery: the same execution is reported, nothing is rerun, approved or relaunched.
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Posted the self-contained report in the conversation.',
      });
      expect(h.store.read(e)!['owner_report'], isNotNull);
      expect(stages(e)['work_report'], 'done');
      expect(
        (h.store.read(e)!['owner_report_failures'] as List),
        hasLength(1),
        reason: 'the failed attempt stays in the history',
      );
      handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect((handoff['owner_report'] as Map)['state'], 'posted');
      expect(
        h.store.reviewOf(e)['at'],
        reviewBefore,
        reason: 'the review is untouched',
      );
      expect(h.manager.recent('demo'), hasLength(1));
      expect(h.decisions.authorizations.forProject('demo'), isEmpty);
      // A repeated report only counts; it never duplicates anything.
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Posted the self-contained report in the conversation.',
      });
      expect((h.store.read(e)!['owner_report'] as Map)['repeats'], 1);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'a failure report needs a reason and cannot be used to change a review or close an effort',
    () async {
      final e = await finished();
      await review(e);
      await expectLater(
        h.tool('record_owner_report', {
          'execution_id': e.id,
          'summary': 'Intended report text for the owner.',
          'report_status': 'failed',
        }),
        throwsA(anything),
      );
      await expectLater(
        h.tool('record_owner_report', {
          'execution_id': e.id,
          'summary': 'Intended report text for the owner.',
          'report_status': 'maybe',
        }),
        throwsA(anything),
      );
      expect(h.store.read(e)!['owner_report_failures'], isNull);
    },
  );
}
