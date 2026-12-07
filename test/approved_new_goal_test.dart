import 'dart:convert';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/transition_events.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The Acme App incident of 2026-11-13: a reviewed, accepted task was
/// recorded `goal_completed`; ChatGPT then saved an exact UI assignment that
/// follows it, the owner authorized its protected operation and approved it,
/// and nothing started (`blocked_by: goal_completed`). The approved plan was
/// owner-approved (`continuation_mode: owner_approved`, so no
/// `development_effort_id`), and the new-goal exemption demanded the completed
/// effort's id. These isolated fixtures replay that sequence.
void main() {
  const owner = {
    'authenticated': true,
    'principal': 'test-owner',
    'oauth_client': 'test',
  };
  const target =
      'Existing review presentation reused for the fixture queue/detail; '
      'development and separate preview only, no live activation.';
  const uiText =
      'Reuse the existing fixture review interface for the queue and one-item '
      'detail, preserving decision semantics, on isolated TEST state. MODE=edit';
  const uiScope = {
    'protected_operations': ['significant_ui_change'],
    'protected_target': target,
  };

  late Harness h;
  late ContinuationReconciler rec;
  setUp(() async {
    h = await Harness.create();
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async =>
          '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    h.tools.review!.reconciler = rec;
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });

  Future<Map<String, Object?>> call(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = const {},
  }) async => (await h.tools.call(name, {
    'project': 'demo',
    ...args,
  }, caller: caller)).structured;

  /// An accepted, reviewed task whose goal the reviewer then completed within
  /// a persistent autonomy effort (the port8771 activation).
  Future<Execution> completedGoal() async {
    final e = await h.run(
      'Activate the already-built review site locally MODE=edit',
    );
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'Independent fixture check of the complete bounded activation.',
    });
    h.autonomy.enable(
      'demo',
      by: 'fixture owner only',
      objective: 'Fixture source-review effort',
      scope: 'Ordinary fixture code and tests; protected operations excluded.',
      fromExecution: e.id,
    );
    await h.tool('record_owner_report', {
      'execution_id': e.id,
      'summary': 'Only the bounded local activation objective is complete.',
      'next_action': 'goal_completed',
      'next_action_reason':
          'The bounded activation objective is complete and independently accepted.',
      'expected_review_at': h.store.reviewOf(e)['at'],
    });
    expect(rec.assess('demo')['state'], 'goal_completed');
    return e;
  }

  Future<Map<String, Object?>> propose(
    Execution e, {
    String text = uiText,
    bool? auto,
    Map<String, Object?> scope = uiScope,
  }) => h.tool('propose_next_assignment', {
    'follows_execution_id': e.id,
    'assignment': text,
    'objective': 'Reuse the existing fixture review interface.',
    'acceptance_criteria':
        'Reused components, preserved semantics, checks pass.',
    'starts_automatically': ?auto,
    ...scope,
  });

  Future<Map<String, Object?>> authorize({
    String what = target,
    List<String> operations = const ['significant_ui_change'],
  }) => call('authorize_assignment', {
    'operations': operations,
    'target': what,
    'scope': 'Exactly the fixture UI reuse; no live activation.',
    'user_request': 'Reuse the existing review interface',
  }, caller: owner);

  Future<Map<String, Object?>> approve(Object? proposal) =>
      call('submit_assignment_decision', {
        'proposal_id': proposal,
        'outcome': 'approve',
        'user_request': 'Reuse the existing review interface',
      }, caller: owner);

  List<Execution> successors(Execution e) => h.manager
      .recent('demo', limit: 50)
      .where((x) => x.followsExecutionId == e.id)
      .toList();

  Future<Map<String, Object?>> handoff() =>
      h.tool('get_pending_handoff', {'source': 'mcp_event'});

  group('the incident sequence', () {
    test('A/B/G/H: completed task -> exact owner-approved UI proposal -> matching authorization -> approval launches once; '
        'the completion and review stay unchanged', () async {
      final e = await completedGoal();
      final completion = jsonEncode(h.store.read(e)!['post_review']);
      final review = jsonEncode(h.store.reviewOf(e));
      // The first save of the text, then the owner's protected-operation authorization and its approval.
      final first = await propose(e, auto: false);
      final grant = await authorize();
      expect(grant['authorization_id'], isNotNull);
      // Before approval nothing runs: the owner-approved plan published after the completion is new work, so it
      // waits for the owner's approval of itself, not for the completed goal.
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      expect(successors(e), isEmpty);
      // ChatGPT republishes the same text naming the authorization and asking for automatic start: the
      // earlier owner-approved save keeps it owner-approved, with no development effort.
      final second = await propose(
        e,
        auto: true,
        scope: {
          ...uiScope,
          'owner_authorization_id': grant['authorization_id'],
        },
      );
      expect(second['proposal_id'], isNot(first['proposal_id']));
      final plan = h.automation.read('demo')['planned'] as Map;
      expect(plan['continuation_mode'], 'owner_approved');
      expect(plan['starts_automatically'], false);
      expect(plan.containsKey('development_effort_id'), isFalse);
      // The superseded first proposal is not launchable; the owner approves the current one.
      await expectLater(
        approve(first['proposal_id']),
        throwsA(isA<ToolError>()),
      );
      expect(successors(e), isEmpty);
      await approve(second['proposal_id']);
      await rec.reconcile('demo');
      final started = successors(e);
      expect(started, hasLength(1), reason: '${rec.assess('demo')}');
      // H: the handoff and the reconciler report the one real execution.
      final status = rec.assess('demo');
      expect(status['state'], isNot('goal_completed'));
      expect(
        h.automation.postReviewStatus('demo')['state'],
        isNot('goal_completed'),
      );
      final running = await handoff();
      expect(running['action'], isNot('none'));
      expect(jsonEncode(running), contains(started.single.id));
      expect([
        status['active_execution'],
        status['successor'],
      ], contains(started.single.id));
      // B: the completed goal and its accepted review are untouched.
      expect(jsonEncode(h.store.read(e)!['post_review']), completion);
      expect(jsonEncode(h.store.reviewOf(e)), review);
      expect(h.store.reviewOf(e)['acceptance_met'], true);
      // G: neither same-text proposal can produce another launch.
      final again = await h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': second['proposal_id'],
      });
      expect(again.structured['execution_id'], started.single.id);
      expect(again.structured['already_started'], true);
      await expectLater(
        h.tools.call('run_claude_task', {
          'project': 'demo',
          'proposal_id': first['proposal_id'],
        }),
        throwsA(isA<ToolError>()),
      );
      await h.manager.waitFor(started.single.id, const Duration(seconds: 30));
      expect(successors(e), hasLength(1));
    });

    test(
      'the approval recorded before the protected authorization launches once the authorization exists',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await approve(p['proposal_id']);
        await rec.reconcile('demo');
        // Approved but its protected operation is not yet authorized: blocked on that, not on completion.
        expect(successors(e), isEmpty);
        expect(rec.assess('demo')['state'], isNot('goal_completed'));
        await authorize();
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1));
      },
    );
  });

  group('C: duplicates and restarts start one execution', () {
    test(
      'repeated approval, overlapping reconciliation, repeated continuation events and a restart',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize();
        await approve(p['proposal_id']);
        await approve(p['proposal_id']);
        await Future.wait([
          for (var i = 0; i < 4; i++) rec.reconcile('demo'),
          h.tools
              .call('run_claude_task', {
                'project': 'demo',
                'proposal_id': p['proposal_id'],
              })
              .then((_) {}, onError: (_) {}),
        ]);
        expect(successors(e), hasLength(1));
        final outbox = McpEventOutbox(
          h.config.stateDir,
          subscriptions: McpEventSubscriptions(
            h.config.stateDir,
            projectIds: () => ['demo'],
            send: (_, _, _) async => (status: 200, body: '', error: null),
          ),
          lookup: h.manager.get,
        );
        addTearDown(outbox.dispose);
        await outbox.enqueueContinuation(e);
        await outbox.enqueueContinuation(e);
        expect(outbox.read(continuationEventIdFor(e.id)), isNotNull);
        await h.manager.waitFor(
          successors(e).single.id,
          const Duration(seconds: 30),
        );
        await h.restart();
        rec.dispose();
        rec = ContinuationReconciler(
          h.manager,
          automation: h.automation,
          recordOf: h.store.read,
          launch: (p, args) async =>
              '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
        );
        await rec.reconcile('demo');
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1));
      },
    );
  });

  group('D: changed or unrelated authority stays blocked', () {
    test(
      'other text never answers the hold, and a changed republish needs a new approval',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize();
        await approve(p['proposal_id']);
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1));
        // Other text never answers the completed goal, even after the approved plan started.
        expect(
          h.autonomy.postReviewBlock('demo', e, promptSha: 'other')?.code,
          'goal_completed',
        );
        expect(successors(e), hasLength(1));
      },
    );

    test(
      'changed assignment text makes the earlier approval and authorization stale',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize();
        // Changed text replaces the plan before approval reaches it: the approval names a superseded proposal.
        await propose(
          e,
          text: '$uiText Also restyle the stacked cards.',
          auto: false,
        );
        await expectLater(approve(p['proposal_id']), throwsA(isA<ToolError>()));
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
        // The authorization was for the earlier text: the changed plan waits for the owner.
        expect(rec.assess('demo')['state'], 'waiting_for_owner');
        expect(
          h.autonomy.postReviewBlock('demo', e, promptSha: 'other')?.code,
          'goal_completed',
        );
      },
    );

    test(
      'a wrong protected target or an unrelated authorization does not cover the approved plan',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize(what: 'A different page entirely');
        await authorize(what: target, operations: const ['production_deploy']);
        await approve(p['proposal_id']);
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
        final status = rec.assess('demo');
        expect(status['state'], 'waiting_for_owner', reason: '$status');
        expect('${status['reason']}', contains('significant_ui_change'));
      },
    );

    test(
      'work published after the completion is a new goal, approved or not and under any effort; a plan saved '
      'before the completion, or other text, stays held',
      () async {
        final e = await completedGoal();
        final completion = (h.store.read(e)!['post_review'] as Map)
            .cast<String, Object?>();
        // Paused, so the rule can be read directly without a launch.
        await h.call('pause_automation', {'project': 'demo'});
        await propose(e, auto: true);
        Map plan() => h.automation.read('demo')['planned'] as Map;
        String sha() => plan()['sha256'] as String;
        expect(plan()['continuation_mode'], 'autonomous');
        expect((plan()['approval'] as Map)['state'], 'pending');
        // The owner's rule: no approval is needed to continue after a completed goal.
        expect(h.autonomy.newGoalProblem('demo', e, completion, sha()), isNull);
        expect(
          h.autonomy.newGoalProblem('demo', e, {
            ...completion,
            'effort_id': 'effort_other',
          }, sha()),
          isNull,
        );
        // A plan published before the completion it would answer: held.
        expect(
          h.autonomy.newGoalProblem('demo', e, {
            ...completion,
            'at': '9999-01-01T00:00:00Z',
          }, sha())?.reason,
          'it was published before the goal was completed',
        );
        // Other text never answers the completion.
        expect(
          h.autonomy.newGoalProblem('demo', e, completion, 'other')?.reason,
          'the assignment text differs from the saved plan',
        );
        expect(successors(e), isEmpty);
      },
    );
  });

  group('E: owner control and other gates remain effective', () {
    test(
      'a paused or stopped project does not start the approved assignment',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize();
        await h.call('pause_automation', {'project': 'demo'});
        await approve(p['proposal_id']).then((_) {}, onError: (_) {});
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
        expect(rec.assess('demo')['state'], 'paused');
        await h.call('stop_automation', {'project': 'demo'});
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
      },
    );

    test(
      'another active writer in the project prevents a second execution',
      () async {
        final e = await completedGoal();
        final p = await propose(e, auto: false);
        await authorize();
        final writer = h.manager.start(
          'demo',
          'Another writer holds the project. MODE=sleep',
          follows: e.id,
          allowRepeat: true,
        );
        await approve(p['proposal_id']).then((_) {}, onError: (_) {});
        await rec.reconcile('demo');
        expect(successors(e).map((x) => x.id), [writer.id]);
        await h.call('stop_claude_task', {
          'execution_id': writer.id,
          'reason': 'Fixture: end the competing writer.',
        });
      },
    );
  });

  group('F: a completion alone starts nothing; new work after it proceeds', () {
    test(
      'a completion and reconciliation launch nothing; a proposal published after it starts once as a new goal',
      () async {
        final e = await completedGoal();
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
        final idle = await handoff();
        expect(idle['action'], 'none');
        expect(idle['active_execution'], isNull);
        // The completion event path itself never reads a plan's text as authority.
        expect(h.autonomy.postReviewBlock('demo', e)?.code, 'goal_completed');
        await propose(e, auto: true, scope: const {});
        await rec.reconcile('demo');
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1), reason: '${rec.assess('demo')}');
        await h.manager.waitFor(
          successors(e).single.id,
          const Duration(seconds: 30),
        );
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1));
      },
    );

    test(
      'new work after the completion still needs its protected operation authorized',
      () async {
        final e = await completedGoal();
        await propose(e, auto: true);
        await rec.reconcile('demo');
        expect(successors(e), isEmpty);
        final status = rec.assess('demo');
        expect(status['state'], isNot('goal_completed'));
        expect('${status['reason']}', contains('significant_ui_change'));
        await authorize();
        await rec.reconcile('demo');
        expect(successors(e), hasLength(1));
      },
    );
  });

  group('I: events stay distinct', () {
    test(
      'two proposal approvals and one start publish distinct facts once each',
      () async {
        final e = await completedGoal();
        final te = TransitionEvents(
          automation: h.automation,
          outbox: McpEventOutbox(
            h.config.stateDir,
            subscriptions: McpEventSubscriptions(
              h.config.stateDir,
              projectIds: () => ['demo'],
              send: (_, _, _) async => (status: 200, body: '', error: null),
            ),
            lookup: h.manager.get,
            send: (_, _, _) async => (status: 200, body: '', error: null),
          ),
          center: OwnerDecisionCenter(h.decisions),
          debounce: const Duration(milliseconds: 20),
        );
        addTearDown(te.dispose);
        await te.reconcile('demo');
        final first = await propose(e, auto: false);
        await approve(first['proposal_id']);
        await te.reconcile('demo');
        final grant = await authorize();
        final second = await propose(
          e,
          auto: true,
          scope: {
            ...uiScope,
            'owner_authorization_id': grant['authorization_id'],
          },
        );
        await approve(second['proposal_id']);
        await rec.reconcile('demo');
        await te.reconcile('demo');
        await te.reconcile('demo');
        final facts = te.facts('demo');
        final decided = facts
            .where((f) => f['kind'] == 'decision_recorded')
            .toList();
        final started = facts
            .where((f) => f['kind'] == 'work_started')
            .toList();
        expect(started, hasLength(1));
        expect(decided.length, greaterThanOrEqualTo(2));
        final ids = [for (final f in facts) jsonEncode(f)];
        expect(ids.toSet(), hasLength(ids.length));
        expect(successors(e), hasLength(1));
      },
    );
  });
}
