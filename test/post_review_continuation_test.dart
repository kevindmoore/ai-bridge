import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

void main() {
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
  Future<Execution> reviewed({bool accepted = true}) async {
    final e = await h.run(
      'Substantial disposable engineering milestone MODE=edit',
    );
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': accepted ? 'reviewed' : 'needs_correction',
      'acceptance_met': accepted,
      'note':
          'Independent fixture check of complete finalized milestone evidence.',
      if (!accepted)
        'open_issues': ['The complete greeting check must be repaired.'],
    });
    return e;
  }

  Map<String, Object?> report(Execution e, String action) => {
    'execution_id': e.id,
    'summary':
        'Posted the independently verified result and explicit next development decision.',
    'next_action': action,
    'next_action_reason':
        'The complete defined development objective and its required checks are satisfied.',
    'expected_review_at': h.store.reviewOf(e)['at'],
  };
  void scope(Execution e, {String project = 'demo'}) {
    h.autonomy.enable(
      project,
      by: 'fixture owner only',
      objective: 'Complete the fixture greeting effort',
      scope:
          'Implement and verify only the fixture greeting effort; no protected operations.',
      fromExecution: e.id,
    );
  }

  test(
    'accepted review plus report is an explicit recoverable missing next action, not completion',
    () async {
      final e = await reviewed();
      final at = h.store.reviewOf(e)['at'];
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'Accepted independent milestone review; no successor assignment was published.',
      });
      expect(rec.assess('demo')['state'], 'awaiting_next_action');
      expect(h.automation.postReviewStatus('demo')['authority'], 'manual');
      final handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect(handoff['action'], 'propose_next');
      expect((handoff['post_review'] as Map)['state'], 'awaiting_next_action');
      expect(h.store.reviewOf(e)['at'], at);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'authority granted after recorded manual gap emits change and queues one stable continuation event',
    () async {
      final e = await reviewed();
      await rec.reconcile('demo');
      final events = <String>[];
      final subs = McpEventSubscriptions(
        h.config.stateDir,
        projectIds: () => ['demo', 'other'],
        send: (_, headers, bytes) async => (status: 200, body: '', error: null),
      );
      final outbox = McpEventOutbox(
        h.config.stateDir,
        subscriptions: subs,
        lookup: h.manager.get,
      );
      addTearDown(outbox.dispose);
      final listener = rec.changes.listen((p) {
        if (rec.assess(p)['authority'] == 'autonomous') {
          events.add(p);
          outbox.enqueueContinuation(e);
        }
      });
      addTearDown(listener.cancel);
      scope(e);
      await rec.reconcile('demo');
      await Future<void>.delayed(Duration.zero);
      await rec.reconcile('demo');
      await Future<void>.delayed(Duration.zero);
      expect(events, ['demo']);
      expect(outbox.read(continuationEventIdFor(e.id))!['execution_id'], e.id);
      expect(h.autonomy.enabled('other'), false);
      expect(h.automation.postReviewStatus('demo')['authority'], 'autonomous');
    },
  );

  test(
    'explicit goal completion persists through restart and blocks automatic continuation without altering review',
    () async {
      final e = await reviewed();
      scope(e);
      final at = h.store.reviewOf(e)['at'];
      await h.tool('record_owner_report', report(e, 'goal_completed'));
      expect(rec.assess('demo')['state'], 'goal_completed');
      expect(h.autonomy.gate('demo', e.id), contains('development goal'));
      final completed = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect(completed['action'], 'none');
      expect(
        completed['instructions'],
        isNot(contains('Finish the post-review decision')),
      );
      await h.restart();
      expect(h.autonomy.enabled('demo'), true);
      expect(h.automation.postReviewStatus('demo')['state'], 'goal_completed');
      expect(h.store.reviewOf(h.manager.get(e.id)!)['at'], at);
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'new work proposed after goal completion launches exactly once, without a further approval (the owner\'s '
    'rule, 2026-11-15); other text never answers the hold',
    () async {
      final e = await reviewed();
      scope(e);
      await h.tool('record_owner_report', report(e, 'goal_completed'));
      final completed = jsonEncode(h.store.read(e)!['post_review']);
      final proposal = await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': e.id,
        'assignment':
            'Prepare the complete new fixture goal and verify its behavior MODE=edit',
        'objective': 'Prepare the new fixture goal',
        'acceptance_criteria': 'All focused fixture checks pass.',
        'starts_automatically': true,
      });
      // Other text than the saved plan never answers the hold.
      expect(
        h.autonomy.postReviewBlock('demo', e, promptSha: 'other')?.code,
        'goal_completed',
      );
      // Published after the completion: a new goal, started by the ordinary continuation.
      expect(rec.assess('demo')['state'], isNot('goal_completed'));
      await rec.reconcile('demo');
      await rec.reconcile('demo');
      final successors = h.manager
          .recent('demo')
          .where((x) => x.followsExecutionId == e.id)
          .toList();
      expect(successors, hasLength(1));
      // A repeated launch of the same approval answers with the one successor.
      final again = await h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposal['proposal_id'],
      });
      expect(again.structured['execution_id'], successors.single.id);
      expect(again.structured['already_started'], true);
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
        hasLength(1),
      );
      // The completed goal and its accepted review are unchanged.
      expect(jsonEncode(h.store.read(e)!['post_review']), completed);
      expect(h.store.reviewOf(e)['acceptance_met'], true);
    },
  );

  test(
    'goal completion rejects stale review, correction outcome and fabricated stop',
    () async {
      final e = await reviewed(accepted: false);
      await expectLater(
        h.tool('record_owner_report', report(e, 'goal_completed')),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        h.tool('record_owner_report', report(e, 'stopped')),
        throwsA(isA<ToolError>()),
      );
      await expectLater(
        h.tool(
          'record_owner_report',
          report(e, 'goal_completed')..['expected_review_at'] = 'old-review',
        ),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.read(e)!['post_review'], isNull);
    },
  );

  test(
    'explicit blocked disposition uses an earlier project decision and preserves an existing report',
    () async {
      final earlier = await reviewed();
      final decision = await h.tool('set_review_status', {
        'execution_id': earlier.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Publish an unrelated production deployment.',
        'decision_blocks': ['production_deployment'],
      });
      final e = await reviewed();
      expect(h.automation.continuation.evaluate('demo')!.block, isNull);
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'The independent directory repair was accepted; no experiment has started.',
      });
      final before = Map.of(h.store.read(e)!['owner_report'] as Map);
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'awaiting_next_action',
      );
      final args = report(e, 'blocked')
        ..['decision_id'] = decision['decision_id'];
      await h.tool('record_owner_report', args);
      final disposition = Map.of(h.store.read(e)!['post_review'] as Map);
      await h.tool('record_owner_report', args);
      expect(h.store.read(e)!['post_review'], disposition);
      expect(
        (h.store.read(e)!['owner_report'] as Map)['summary'],
        before['summary'],
      );
      expect(
        (h.store.read(e)!['owner_report'] as Map)['recorded_at'],
        before['recorded_at'],
      );
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'waiting_for_owner',
      );
      await h.restart();
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'waiting_for_owner',
      );
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
        isEmpty,
      );
      await expectLater(
        h.tool('record_owner_report', args..['expected_review_at'] = 'stale'),
        throwsA(isA<ToolError>()),
      );
      expect(h.store.read(e)!['post_review'], disposition);
      await h.call('set_review_status', {
        'execution_id': earlier.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': false,
      });
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'awaiting_next_action',
      );
      expect(h.store.read(e)!['post_review'], disposition);
    },
  );

  test(
    'scoped grant rejects foreign roots and unrelated later executions while retaining explicit scope',
    () async {
      final e = await reviewed();
      expect(() => scope(e, project: 'other'), throwsArgumentError);
      scope(e);
      final settings = h.autonomy.read('demo');
      expect(
        (settings['development_effort'] as Map)['root_execution_id'],
        e.id,
      );
      final other = h.manager.start(
        'demo',
        'Deliberately unrelated fixture root MODE=edit',
      );
      await h.manager.waitFor(other.id, const Duration(seconds: 30));
      await h.completion(other);
      await h.call('set_review_status', {
        'execution_id': other.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      expect(
        h.autonomy.gate('demo', other.id),
        contains('outside the owner-authorized'),
      );
      expect(h.manager.recent('other'), isEmpty);
    },
  );

  test(
    'blocked refuses unknown, cross-project and superseded decisions without changing a report',
    () async {
      final foreign = await h.run(
        'Independent other-project fixture.',
        project: 'other',
      );
      await h.completion(foreign);
      final d = await h.tool('set_review_status', {
        'execution_id': foreign.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Publish the other project production release.',
      });
      final previous = await reviewed();
      final closed = await h.tool('set_review_status', {
        'execution_id': previous.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Publish the earlier fixture production release.',
      });
      await h.call('set_review_status', {
        'execution_id': previous.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': false,
      });
      final e = await reviewed();
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary':
            'Accepted fixture preparation; no inference or successor started.',
      });
      final before = jsonEncode(h.store.read(e)!['owner_report']);
      for (final id in ['invented', d['decision_id'], closed['decision_id']]) {
        await expectLater(
          h.tool(
            'record_owner_report',
            report(e, 'blocked')..['decision_id'] = id,
          ),
          throwsA(isA<ToolError>()),
        );
        expect(h.store.read(e)!['post_review'], isNull);
        expect(jsonEncode(h.store.read(e)!['owner_report']), before);
      }
      expect(h.decisions.open('other').single['id'], d['decision_id']);
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
        isEmpty,
      );
    },
  );

  test(
    'a resolved owner decision does not erase the independent technical blocker recorded with it',
    () async {
      final e = await reviewed();
      final d = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation': 'Choose the exploratory fixture run.',
      });
      await h.tool(
        'record_owner_report',
        report(e, 'blocked')
          ..['decision_id'] = d['decision_id']
          ..['next_action_reason'] =
              "Owner must choose the exploratory run. Additionally propose_next_assignment failed: 'This build target is not supported by the existing deploy adapter.' No proposal registered.",
      );
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'waiting_for_owner',
      );
      await h.call('resolve_user_decision', {
        'project': 'demo',
        'decision_id': d['decision_id'],
        'user_request': 'Run the exploratory fixture diagnostic.',
        'decision': 'exploratory',
      });
      expect(h.decisions.open('demo'), isEmpty);
      final post = h.automation.postReviewStatus('demo');
      expect(post['state'], 'blocked');
      expect(post['blocked_by'], 'technical_blocker');
      expect(post['reason'], contains('not supported by the existing'));
      expect(post['reason'], isNot(contains('Owner must choose')));
      final assessed = rec.assess('demo');
      expect(assessed['state'], 'blocked');
      expect(
        h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
        isEmpty,
        reason: 'nothing launches because the owner decision cleared',
      );
    },
  );

  test('a cleared decision with no technical part is the plain missing next action', () async {
    final e = await reviewed();
    final d = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation': 'Choose the fixture direction.',
    });
    await h.tool(
      'record_owner_report',
      report(e, 'blocked')..['decision_id'] = d['decision_id'],
    );
    await h.call('resolve_user_decision', {
      'project': 'demo',
      'decision_id': d['decision_id'],
      'user_request': 'Use the first fixture direction.',
      'decision': 'first',
    });
    expect(h.automation.postReviewStatus('demo')['state'], 'awaiting_next_action');
  });

  test('blocked refuses an older review once its successor exists', () async {
    final e = await reviewed();
    final d = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'user_decision_required': true,
      'decision_kind': 'protected_operation',
      'decision_operation': 'Publish the fixture production release.',
    });
    final successor = h.manager.start(
      'demo',
      'Independent successor fixture.',
      follows: e.id,
    );
    await h.manager.waitFor(successor.id, const Duration(seconds: 30));
    await h.completion(successor);
    await expectLater(
      h.tool(
        'record_owner_report',
        report(e, 'blocked')..['decision_id'] = d['decision_id'],
      ),
      throwsA(isA<ToolError>()),
    );
    expect(h.store.read(e)!['post_review'], isNull);
    expect(
      h.manager.recent('demo').where((x) => x.followsExecutionId == e.id),
      hasLength(1),
    );
  });

  test(
    'changing effort version invalidates a published autonomous proposal',
    () async {
      final e = await reviewed();
      scope(e);
      final args = {
        'project': 'demo',
        'assignment':
            'Implement the complete next fixture milestone with substantial verification MODE=edit',
        'objective': 'Complete next fixture milestone',
        'acceptance_criteria': 'Focused fixture checks pass.',
        'follows_execution_id': e.id,
        'starts_automatically': true,
      };
      final plan = await h.tool('propose_next_assignment', args);
      scope(e);
      expect(rec.assess('demo')['state'], 'blocked');
      await expectLater(
        h.tools.call('run_claude_task', {
          'project': 'demo',
          'proposal_id': plan['proposal_id'],
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );
  test(
    'a proposal-specific decision can be reported blocked without blocking independent work',
    () async {
      final e = await reviewed();
      scope(e);
      final d = await h.tool('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'decision_kind': 'protected_operation',
        'decision_operation': 'Publish production fixture output.',
        'decision_blocks': ['production_deployment'],
      });
      expect(h.automation.continuation.evaluate('demo')!.block, isNull);
      await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': e.id,
        'assignment':
            'Prepare the complete fixture milestone that depends on its owner decision.',
        'objective': 'Prepare dependent fixture milestone',
        'acceptance_criteria': 'Owner decision and all checks verified.',
        'starts_automatically': true,
        'depends_on_decisions': [d['decision_id']],
      });
      expect(
        h.automation.continuation.evaluate('demo')!.plannedBlock,
        isNotNull,
      );
      await h.tool(
        'record_owner_report',
        report(e, 'blocked')..['decision_id'] = d['decision_id'],
      );
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'waiting_for_owner',
      );
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      expect(h.manager.recent('demo'), hasLength(1));
    },
  );

  test(
    'new verified evidence invalidates goal completion and restores correction planning',
    () async {
      final e = await reviewed();
      scope(e);
      await h.tool('record_owner_report', report(e, 'goal_completed'));
      final path = File('${e.dir}/completion.json');
      final record = jsonDecode(path.readAsStringSync()) as Map;
      record['unresolved_new'] = 1;
      record['unresolved_items'] = [
        {'origin': 'new', 'title': 'New verified fixture failure'},
      ];
      path.writeAsStringSync(jsonEncode(record));
      expect(h.autonomy.kindFor(e), 'correction');
      expect(
        h.automation.postReviewStatus('demo')['state'],
        'awaiting_next_action',
      );
      expect(rec.assess('demo')['state'], 'awaiting_next_action');
    },
  );

  test(
    'queued scoped successor is held if its authority changes before spawn',
    () async {
      final e = await reviewed();
      scope(e);
      final proposal = await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': e.id,
        'assignment':
            'Implement a complete next fixture milestone and verify its behavior MODE=edit',
        'objective': 'Complete queued fixture milestone',
        'acceptance_criteria': 'All focused fixture checks pass.',
        'starts_automatically': true,
      });
      var calls = 0;
      h.manager.launchGate = (p) => ++calls == 1
          ? h.automation.blocker(p)
          : 'Disposable fixture holds before spawn.';
      final result = await h.tools.call('run_claude_task', {
        'project': 'demo',
        'proposal_id': proposal['proposal_id'],
      });
      final queued = h.manager.get(
        result.structured['execution_id'] as String,
      )!;
      while (queued.heldReason == null) {
        expect(queued.pid, isNull);
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      scope(e);
      h.manager.launchGate = h.automation.blocker;
      await h.automation.resume(
        'demo',
        by: 'fixture owner',
        userRequest: 'Check the queued fixture under its changed effort.',
      );
      for (
        var i = 0;
        i < 100 &&
            !'${queued.heldReason}'.contains('development effort changed');
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(queued.heldReason, contains('development effort changed'));
      expect(queued.pid, isNull);
      expect(queued.state, ExecutionState.queued);
    },
  );

  test(
    'local CLI records exactly the selected fixture effort, not another project',
    () async {
      final e = await reviewed();
      final result = await Process.run(Platform.resolvedExecutable, [
        'bin/bridge_server.dart',
        'autonomy',
        'enable',
        '--config',
        h.configPath,
        '--project',
        'demo',
        '--objective',
        'Complete the fixture greeting effort',
        '--scope',
        'Only the fixture greeting and its regression checks; no protected operations.',
        '--from-execution',
        e.id,
      ]);
      expect(result.exitCode, 0, reason: '${result.stderr}');
      expect(
        (h.autonomy.read('demo')['development_effort']
            as Map)['root_execution_id'],
        e.id,
      );
      expect(h.autonomy.enabled('other'), false);
    },
  );
}
