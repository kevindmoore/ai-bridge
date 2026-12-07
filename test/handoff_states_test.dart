import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';
import 'support_review.dart';

/// get_pending_handoff for every state a real project passes through, each from the sources that call it.
/// Isolated fixtures only. The request must never fail internally, and the review token / claim rules hold.
void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<Map> poll(String source) =>
      h.tool('get_pending_handoff', {'project': 'demo', 'source': source});

  test(
    'an active execution: wait, from every source, and nothing is claimed',
    () async {
      final e = h.manager.start(
        'demo',
        'Running work MODE=sleep',
        allowRepeat: true,
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      for (final source in [
        'conversation',
        'mcp_event',
        'github_event',
        'scheduled_task',
      ]) {
        final d = await poll(source);
        expect(d['action'], 'wait', reason: source);
        expect('${d['instructions']}', contains(e.id));
      }
      expect(
        ReviewClaims(h.config.stateDir).read(e.id)['state'],
        isNot('claimed'),
      );
    },
  );

  test(
    'completed and unreviewed: one reviewer holds the review; another source waits; the token is preserved',
    () async {
      final e = await h.run('Finished, awaiting review');
      await h.completion(e);
      final first = await poll('conversation');
      expect(first['action'], 'review');
      expect('${first['instructions']}', contains('review_token='));
      final again = await poll('conversation');
      expect(again['action'], anyOf('review', 'wait'));
      final other = await poll('mcp_event');
      expect(
        other['action'],
        'wait',
        reason:
            'an existing review claim is never taken over by another source',
      );
      final claim = ReviewClaims(h.config.stateDir).read(e.id);
      expect(claim['generation'], isA<int>());
    },
  );

  test(
    'a review claimed by the event route can be taken over by the conversation only with a new fenced generation',
    () async {
      final e = await h.run('Finished, claimed by the event route');
      await h.completion(e);
      final held = await poll('mcp_event');
      expect(held['action'], 'review');
      final oldGeneration =
          ReviewClaims(h.config.stateDir).read(e.id)['generation'] as int;
      final conversation = await poll('conversation');
      final newGeneration =
          ReviewClaims(h.config.stateDir).read(e.id)['generation'] as int;
      if (conversation['action'] == 'review') {
        expect(
          newGeneration,
          greaterThan(oldGeneration),
          reason: 'a takeover is a new fenced generation',
        );
        // The previous holder's token is rejected, never merged.
        await expectLater(
          h.call('set_review_status', {
            'execution_id': e.id,
            'status': 'reviewed',
            'acceptance_met': true,
            'review_token': oldGeneration,
          }),
          throwsA(anything),
        );
        expect(h.store.reviewOf(e)['status'], isNot('reviewed'));
      } else {
        expect(conversation['action'], 'wait');
        expect(newGeneration, oldGeneration);
      }
    },
  );

  test('already reviewed: no review is asked for again', () async {
    final e = await h.run('Finished and reviewed');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    final d = await poll('conversation');
    expect(d['action'], isNot('review'));
    expect(d['action'], isNotNull);
  });

  test(
    'a blocked continuation (owner decision required, no proposal) is reported, not failed',
    () async {
      final e = await h.run('Reviewed with an open decision');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation':
            '(A) Run the diagnostic, or (B, recommended) defer it.',
      });
      final d = await poll('conversation');
      expect(d['action'], isNot('review'));
      expect(
        (d['owner_decisions'] as Map?)?['pending'],
        isNotEmpty,
        reason: 'the unresolved decision stays in the report',
      );
    },
  );

  test(
    'an existing successor is reported as running work; no duplicate is possible',
    () async {
      final root = await h.run('Predecessor');
      await h.completion(root);
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': root.id,
        'assignment': 'Successor MODE=sleep',
        'objective': 'Successor objective',
        'acceptance_criteria': 'Done.',
        'starts_automatically': false,
      });
      final successor = h.manager.start(
        'demo',
        'Successor MODE=sleep',
        allowRepeat: true,
        follows: root.id,
        continuation: {'kind': 'next'},
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final d = await poll('conversation');
      expect(d['action'], 'wait');
      expect('${d['instructions']}', contains(successor.id));
      final again = await poll('mcp_event');
      expect(again['action'], 'wait');
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == root.id),
        hasLength(1),
      );
    },
  );

  test(
    'the completion-event path obtains the event contract, the handoff with its token, and the review evidence',
    () async {
      final e = await h.run('Finished, announced by a completion event');
      await h.completion(e);
      final event = await h.tool('get_completion_event', {
        'event_id': 'evt-${e.id}',
      });
      expect((event['event'] as Map)['duplicate'], false);
      expect((event['next'] as Map)['action'], 'review');
      final handoff = await poll('mcp_event');
      expect(handoff['action'], 'review');
      final token = ReviewClaims(h.config.stateDir).read(e.id)['generation'];
      expect('${handoff['instructions']}', contains('review_token=$token'));
      final evidence = await h.tool('get_review_evidence', {
        'execution_id': e.id,
      });
      expect(evidence, isNotEmpty);
      // The exact token records the review; a decision with any other token is refused.
      await expectLater(
        h.call('set_review_status', {
          'execution_id': e.id,
          'status': 'reviewed',
          'acceptance_met': true,
          'review_token': '${(token as int) + 7}',
        }),
        throwsA(anything),
      );
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': token,
      });
      final after = await poll('mcp_event');
      expect(after['action'], isNot('review'));
    },
  );
}
