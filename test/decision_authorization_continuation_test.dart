import 'dart:io';
import 'dart:convert';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/decision_aftermath.dart';
import 'package:ai_bridge/src/review/transition_events.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Live case: a failed review (needs_correction, acceptance_met false) raised architecture concerns and ONE protected
/// decision ("authorize one bounded correction"). The owner approved it in the Monitor, which records a
/// decision-scoped authorization. No proposal exists and nothing runs. Every read API must then say the same true thing:
/// the owner answered; the reviewer (ChatGPT) must save a correction proposal; no assignment is approved or started.
void main() {
  late Harness h;
  ContinuationReconciler? reconciler;
  const reason =
      'Thirty new architecture guard constructs were introduced; refactor them away and rerun the guard.';
  const operation =
      'Authorize one bounded non-shipping correction of the new guard violations while preserving the green cases. '
      'No model inference, paid APIs, production deployment or database changes.';
  const monitorCaller = {
    'channel': 'monitor',
    'authenticated': true,
    'access': 'remote',
  };

  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
  });
  tearDown(() async {
    reconciler?.dispose();
    reconciler = null;
    await h.shutdown();
    h.dispose();
  });

  ContinuationReconciler rec() => reconciler ??= ContinuationReconciler(
    h.manager,
    automation: h.automation,
    recordOf: h.store.read,
    launch: (p, args) async =>
        '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
  );

  void wireSummaries() => h.tools.review!.summaries = ProjectSummaries(
    h.manager,
    automation: h.automation,
    recordOf: h.store.read,
    reconciler: rec(),
  );

  /// The failed review with its architecture concern and the one protected decision, exactly as the live review.
  Future<(Execution, String)> failedReview({
    List<String> blocks = const ['architecture_change'],
    String kind = 'protected_operation',
  }) async {
    final e = await h.run('Disposable architecture-guard work.');
    await h.completion(e);
    final review = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'architecture_concerns': true,
      'user_decision_required': true,
      'decision_kind': kind,
      if (kind != 'judgment') 'decision_blocks': blocks,
      'decision_operation': operation,
      'note': reason,
      'open_issues': [reason],
    });
    return (e, review['decision_id'] as String);
  }

  Map<String, Object?> decisionOf(String id) =>
      OwnerDecisionCenter(h.decisions).get('demo', id)!;

  /// The Monitor's owner action for [outcome] on the decision, as the Approval Center submits it.
  Map<String, Object?> ownerActs(String id, String outcome, {String? words}) {
    final d = decisionOf(id);
    final action = (d['actions'] as List).cast<Map>().firstWhere(
      (a) => a['outcome'] == outcome,
    );
    return OwnerDecisionCenter(h.decisions).submit(
      'demo',
      id,
      outcome: outcome,
      expectedVersion: '${d['version']}',
      userRequest:
          words ??
          'Confirmed in the Bridge Monitor: $outcome exactly this operation.',
      caller: monitorCaller,
      source: 'monitor',
      requestId: 'fixture-$outcome-${DateTime.now().microsecondsSinceEpoch}',
      confirmation: '${action['confirmation']}',
    );
  }

  List<Execution> successors(Execution e) => h.manager
      .recent(e.projectId)
      .where((x) => x.followsExecutionId == e.id)
      .toList();

  /// All four read surfaces, as the live checks read them.
  Future<Map<String, Map<String, Object?>>> surfaces() async {
    wireSummaries();
    return {
      'assess': rec().assess('demo'),
      'summary': await h.tool('get_project_summary', {'project': 'demo'}),
      'automation': await h.tool('get_automation_status', {'project': 'demo'}),
      'handoff': await h.tool('get_pending_handoff', {'project': 'demo'}),
    };
  }

  /// True when the surfaces still hold the project for the owner's judgment.
  bool ownerHeld(Map<String, Map<String, Object?>> s) =>
      s['assess']!['state'] == 'waiting_for_owner' ||
      jsonEncode(s['summary']).contains('owner_judgment_required') ||
      s['handoff']!['action'] == 'needs_user';

  Future<Map<String, Object?>> propose(
    Execution e, {
    Map<String, Object?> extra = const {},
  }) => h.tool('propose_next_assignment', {
    'project': 'demo',
    'follows_execution_id': e.id,
    'assignment':
        'Refactor the guard violations away; rerun the guard and focused tests.',
    'objective': 'Remove new architecture-guard violations',
    'acceptance_criteria':
        'No new guard violations; the green cases stay green.',
    'milestone_number': 7,
    'milestone_name': 'Guard correction',
    'continuation_kind': 'correction',
    'correction_reason': reason,
    ...extra,
  });

  group('the exact approved decision with no proposal yet', () {
    test(
      'the owner answer clears the owner hold; the reviewer must save a correction proposal; nothing starts',
      () async {
        final (e, id) = await failedReview();
        // Before the owner acts the hold is genuine.
        expect(rec().assess('demo')['state'], 'waiting_for_owner');
        expect(rec().assess('demo')['blocked_by'], 'owner_judgment');
        final reviewBefore = jsonEncode(h.store.reviewOf(e));

        ownerActs(id, 'approve');
        expect(decisionOf(id)['state'], 'authorized_by_owner');
        expect(h.decisions.open('demo'), isEmpty);

        final s = await surfaces();
        for (final entry in s.entries) {
          expect(
            jsonEncode(entry.value),
            isNot(contains('owner_judgment_required')),
            reason: entry.key,
          );
        }
        expect(
          s['assess']!['state'],
          'awaiting_next_action',
          reason: jsonEncode(s['assess']),
        );
        expect(
          s['handoff']!['action'],
          'propose_next',
          reason: jsonEncode(s['handoff']),
        );
        expect(ownerHeld(s), isFalse);

        // The next actor is named and the approval is not mistaken for an assignment approval.
        final post = s['assess']!['post_review'] as Map;
        expect(post['next_actor'], 'reviewer');
        expect(post['next_actor_label'], contains('ChatGPT'));
        expect(post['owner_decision_answered'], true);
        expect(post['assignment_approved'], false);
        expect(post['work_started'], false);
        expect(post['decision_id'], id);
        expect(post['reason'], contains('not an approval of any assignment'));
        final after = decisionAftermath(s['assess']!);
        expect(after['next_actor'], 'reviewer');
        expect(after['label'], contains('ChatGPT'));
        expect(after['work_started'], false);
        expect((s['handoff']!['post_review'] as Map)['next_actor'], 'reviewer');
        expect(
          ((s['summary']!['automation'] as Map)['post_review']
              as Map)['next_actor'],
          'reviewer',
        );

        // The failed review is preserved verbatim; no assignment was approved; nothing started.
        expect(jsonEncode(h.store.reviewOf(e)), reviewBefore);
        expect(h.store.reviewOf(e)['acceptance_met'], false);
        expect(h.store.reviewOf(e)['architecture_concerns'], true);
        expect(h.automation.read('demo')['planned'], isNull);
        expect(successors(e), isEmpty);
        expect(h.manager.activeFor('demo'), isNull);
      },
    );
  });

  group('persistent autonomous authority (the live configuration)', () {
    test(
      'the answer clears the hold for the reviewer; no owner hold, no start, no launch gate bypassed',
      () async {
        h.autonomy.enable('demo', by: 'test');
        final (e, id) = await failedReview();
        expect(ownerHeld(await surfaces()), isTrue);
        ownerActs(id, 'approve');
        final s = await surfaces();
        expect(ownerHeld(s), isFalse, reason: jsonEncode(s['assess']));
        expect(s['handoff']!['action'], isNot('needs_user'));
        final post = s['handoff']!['post_review'] as Map;
        expect(post['next_actor'], 'reviewer');
        expect(post['assignment_approved'], false);
        expect(post['reason'], contains('routine launch gates'));
        expect(
          s['handoff']!['instructions'],
          contains('do not ask them for it again'),
        );
        expect(
          s['handoff']!['instructions'],
          contains('approves no assignment'),
        );
        expect(successors(e), isEmpty);
        expect(h.manager.activeFor('demo'), isNull);
        await rec().reconcile('demo');
        expect(
          successors(e),
          isEmpty,
          reason: 'repairing the hold never launches anything',
        );
        // A protected architecture proposal is still gated by its own exact authorization.
        final p = await propose(
          e,
          extra: {
            'protected_operations': ['architecture_change'],
            'protected_target': 'Question-architecture guard constructs only',
          },
        );
        await expectLater(
          h.tools.call('run_claude_task', {
            'project': 'demo',
            'follows_execution_id': e.id,
            'continuation_kind': 'correction',
            'proposal_id': p['proposal_id'],
          }),
          throwsA(isA<ToolError>()),
        );
        expect(successors(e), isEmpty);
      },
    );
  });

  group('decisions that are not authorized keep the hold', () {
    test('pending', () async {
      final (e, _) = await failedReview();
      final s = await surfaces();
      expect(ownerHeld(s), isTrue);
      expect(s['assess']!['blocked_by'], 'owner_judgment');
      expect(successors(e), isEmpty);
    });

    test('deferred', () async {
      final (e, id) = await failedReview();
      ownerActs(id, 'defer');
      expect(h.decisions.open('demo'), isNotEmpty);
      final s = await surfaces();
      expect(ownerHeld(s), isTrue);
      expect(
        jsonEncode(s['assess']),
        isNot(contains('"owner_decision_answered":true')),
      );
      expect(successors(e), isEmpty);
    });

    test('rejected', () async {
      final (e, id) = await failedReview();
      ownerActs(id, 'reject');
      final s = await surfaces();
      expect(jsonEncode(s), isNot(contains('"owner_decision_answered":true')));
      expect(s['assess']!['state'], isNot('awaiting_next_action'));
      expect(h.automation.read('demo')['planned'], isNull);
      expect(successors(e), isEmpty);
    });

    test('revoked authorization reopens the hold', () async {
      final (e, id) = await failedReview();
      ownerActs(id, 'approve');
      expect(ownerHeld(await surfaces()), isFalse);
      final grant = h.decisions.authorizations.forDecision('demo', id)!;
      h.decisions.authorizations.revoke(
        'demo',
        '${grant['id']}',
        userRequest: 'The fixture owner revokes the authorization.',
        caller: const {'channel': 'local_cli'},
        by: 'fixture owner',
      );
      expect(decisionOf(id)['state'], isNot('authorized_by_owner'));
      final s = await surfaces();
      expect(ownerHeld(s), isTrue, reason: jsonEncode(s['assess']));
      expect(jsonEncode(s), isNot(contains('"owner_decision_answered":true')));
      expect(successors(e), isEmpty);
    });
  });

  group(
    'an authorization for another operation or scope does not answer the concern',
    () {
      test('a decision that gates a different operation', () async {
        final (e, id) = await failedReview(blocks: const ['schema_migration']);
        ownerActs(id, 'approve');
        expect(decisionOf(id)['state'], 'authorized_by_owner');
        final s = await surfaces();
        expect(ownerHeld(s), isTrue, reason: jsonEncode(s['assess']));
        expect(s['assess']!['blocked_by'], 'owner_judgment');
        expect(successors(e), isEmpty);
      });

      test(
        'an authorization naming another decision of the same project',
        () async {
          final (e, id) = await failedReview();
          OwnerAuthorizations(h.manager).grant(
            'demo',
            operations: {'architecture_change'},
            scope: 'Exactly decision dec-some-other-decision: something else.',
            userRequest: 'The fixture owner authorizes a different decision.',
            caller: const {'channel': 'local_cli'},
            by: 'fixture owner',
            decisionId: 'dec-some-other-decision',
          );
          expect(decisionOf(id)['state'], isNot('authorized_by_owner'));
          expect(ownerHeld(await surfaces()), isTrue);
          expect(successors(e), isEmpty);
        },
      );

      test(
        'a later proposal for another operation or a non-correction is not answered by it',
        () async {
          final (e, id) = await failedReview();
          ownerActs(id, 'approve');
          final p = await propose(
            e,
            extra: {
              'protected_operations': ['schema_migration'],
              'protected_target': 'The scoring schema',
            },
          );
          final s = await surfaces();
          expect(
            jsonEncode(s['assess']),
            contains('waiting_for_owner'),
            reason: jsonEncode(s['assess']),
          );
          expect(
            s['assess']!['blocked_by'],
            anyOf('owner_judgment', 'protected_operation'),
          );
          expect(p['proposal_id'], isNotNull);
          expect(successors(e), isEmpty);
        },
      );
    },
  );

  group('a later proposal still passes the existing gates', () {
    test(
      'a protected proposal needs its own exact authorization; the decision authorization never covers a launch',
      () async {
        final (e, id) = await failedReview();
        ownerActs(id, 'approve');
        final p = await propose(
          e,
          extra: {
            'protected_operations': ['architecture_change'],
            'protected_target': 'Question-architecture guard constructs only',
          },
        );
        expect(p['proposal_id'], isNotNull);
        final s = await surfaces();
        expect(s['assess']!['state'], 'waiting_for_owner');
        expect(
          s['assess']!['blocked_by'],
          isNot('owner_judgment'),
          reason: jsonEncode(s['assess']),
        );
        await expectLater(
          h.tools.call('run_claude_task', {
            'project': 'demo',
            'proposal_id': p['proposal_id'],
          }),
          throwsA(isA<ToolError>()),
        );
        await rec().reconcile('demo');
        expect(successors(e), isEmpty);
        expect(h.manager.activeFor('demo'), isNull);
      },
    );

    test(
      'an unprotected correction proposal needs the exact owner approval, then launches exactly one successor',
      () async {
        final (e, id) = await failedReview();
        ownerActs(id, 'approve');
        final p = await propose(
          e,
          extra: {
            'assignment': 'Refactor the guard violations away. MODE=edit',
          },
        );
        expect(rec().assess('demo')['state'], 'waiting_for_owner');
        expect(rec().assess('demo')['blocked_by'], 'assignment_approval');
        await rec().reconcile('demo');
        expect(
          successors(e),
          isEmpty,
          reason: 'a proposal alone starts nothing',
        );
        final out = await h.tools.call(
          'submit_assignment_decision',
          {
            'project': 'demo',
            'proposal_id': p['proposal_id'],
            'outcome': 'approve',
            'user_request': 'I approve this exact correction proposal.',
          },
          caller: const {
            'authenticated': true,
            'principal': 'proposal-owner',
            'oauth_client': 'test',
          },
        );
        expect(
          out.structured['launch_state'],
          isNot('blocked'),
          reason: jsonEncode(out.structured),
        );
        await rec().reconcile('demo');
        expect(successors(e), hasLength(1));
      },
    );
  });

  group('repeated reconciliation and restart', () {
    test(
      'the answered state is stable and nothing is duplicated or launched',
      () async {
        final (e, id) = await failedReview();
        ownerActs(id, 'approve');
        for (var i = 0; i < 3; i++) {
          await rec().reconcile('demo');
          await rec().reconcile('demo', trigger: 'restart');
        }
        expect(rec().assess('demo')['state'], 'awaiting_next_action');
        await h.restart();
        reconciler?.dispose();
        reconciler = null;
        await rec().reconcile('demo', trigger: 'restart');
        final s = await surfaces();
        expect(s['assess']!['state'], 'awaiting_next_action');
        expect(ownerHeld(s), isFalse);
        expect((s['assess']!['post_review'] as Map)['next_actor'], 'reviewer');
        expect(h.automation.read('demo')['planned'], isNull);
        expect(
          h.automation.read('demo')['proposal_history'] ?? const [],
          isEmpty,
        );
        expect(successors(e), isEmpty);
        expect(h.manager.recent('demo'), hasLength(1));
      },
    );
  });

  group('owner.decision_recorded payload', () {
    test(
      'reports the post-commit state, and retries or a restart add no second event',
      () async {
        final (e, id) = await failedReview();
        final te = TransitionEvents(
          automation: h.automation,
          outbox: McpEventOutbox(
            h.config.stateDir,
            subscriptions: McpEventSubscriptions(
              h.config.stateDir,
              projectIds: () => ['demo'],
              send: (u, hd, b) async => (status: 200, body: '', error: null),
            ),
            lookup: h.manager.get,
            send: (u, hd, b) async => (status: 200, body: '', error: null),
          ),
          center: OwnerDecisionCenter(h.decisions),
          debounce: const Duration(milliseconds: 20),
        );
        addTearDown(te.dispose);
        // The first scan only sets the baseline (history before it is never replayed); the owner acts after it.
        await te.reconcile('demo');
        await Future<void>.delayed(const Duration(milliseconds: 5));
        ownerActs(id, 'approve');
        final facts = te
            .facts('demo')
            .where((f) => f['name'] == 'owner.decision_recorded')
            .toList();
        expect(facts, hasLength(1));
        final fact = facts.single;
        expect((fact['decision'] as Map)['state_after'], 'authorized_by_owner');
        expect(
          decisionOf(id)['state'],
          'authorized_by_owner',
          reason: 'a fresh decision read agrees',
        );
        // Same recorded transition, same payload and key, however often it is derived.
        expect(jsonEncode(te.facts('demo')), jsonEncode(te.facts('demo')));
        await te.reconcile('demo');
        await te.reconcile('demo');
        final ledger =
            jsonDecode(
                  File(
                    '${h.config.stateDir}/transition_events/demo.json',
                  ).readAsStringSync(),
                )
                as Map;
        expect(
          (ledger['entries'] as Map).keys.where(
            (k) => '$k'.startsWith('decision:'),
          ),
          hasLength(1),
        );
        expect(
          ((ledger['entries'] as Map).values.single as Map)['id'],
          isNotNull,
        );
        final firstId = ((ledger['entries'] as Map).values.single as Map)['id'];
        await te.reconcile('demo');
        final again =
            jsonDecode(
                  File(
                    '${h.config.stateDir}/transition_events/demo.json',
                  ).readAsStringSync(),
                )
                as Map;
        expect(((again['entries'] as Map).values.single as Map)['id'], firstId);
        expect(successors(e), isEmpty);
      },
    );
  });

  group('every surface agrees', () {
    test(
      'monitor aftermath, summary, automation and handoff name the same next actor and no owner hold',
      () async {
        final (_, id) = await failedReview();
        ownerActs(id, 'approve');
        final s = await surfaces();
        final actors = {
          (s['assess']!['post_review'] as Map)['next_actor'],
          (s['handoff']!['post_review'] as Map)['next_actor'],
          (s['automation']!['post_review'] as Map)['next_actor'],
          ((s['summary']!['automation'] as Map)['post_review']
              as Map)['next_actor'],
          decisionAftermath(s['assess']!)['next_actor'],
        };
        expect(actors, {'reviewer'});
        expect(s['summary']!['headline'], contains('ChatGPT'));
        expect(ownerHeld(s), isFalse);
        expect(s['automation']!.toString(), isNot(contains('owner_judgment')));
      },
    );
  });
}
