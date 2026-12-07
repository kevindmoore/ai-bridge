import 'dart:convert';
import 'package:test/test.dart';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'support_review.dart';

void main() {
  late Harness h;
  late ContinuationReconciler rec;
  late String oldDecision, currentDecision;
  late Map plan;
  void attach() {
    rec = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async =>
          (await h.tools.call(
                'run_claude_task',
                args,
              )).structured['execution_id']
              as String,
    );
    h.tools.review!
      ..reconciler = rec
      ..summaries = ProjectSummaries(
        h.manager,
        automation: h.automation,
        recordOf: h.store.read,
        reconciler: rec,
      );
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions)
      ..reconciler = rec;
  }

  Future<String> decision(Execution e, String operation) async =>
      (await h.tool('set_review_status', {
            'execution_id': e.id,
            'status': 'reviewed',
            'acceptance_met': true,
            'user_decision_required': true,
            'decision_kind': 'protected_operation',
            'decision_blocks': ['architecture_change'],
            'decision_operation': operation,
          }))['decision_id']
          as String;
  Future<Map> propose(Execution e, String d, String target, String mode) async {
    await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'assignment':
          'Implement and validate exact isolated $target research preparation only. No inference or production adoption. MODE=$mode',
      'objective': 'Verify $target preparation',
      'acceptance_criteria':
          'All isolated fixture checks pass with the exact boundaries intact.',
      'protected_operations': ['architecture_change'],
      'protected_target': target,
      'depends_on_decisions': [d],
      'continuation_mode': 'owner_approved',
    });
    return h.automation.read('demo')['planned'] as Map;
  }

  Future<Map> action(String name, Map p) =>
      MonitorOwnerActions(
        h.monitor,
        allowLaunch: true,
        launch: (p, args) async =>
            (await h.tools.runOwnerTask({...args, 'project': p})).structured,
      ).submit('demo', {
        'action': name,
        'proposal_id': p['proposal_id'],
        'proposal_version': canonicalSha256(p),
        'confirmation': name == 'authorize_proposal_scope'
            ? 'Authorize demo ${p['proposal_id']} SHA256 ${p['sha256']}: architecture_change; target: ${(p['scope'] as Map)['protected_target']}. Exact assignment only; no other protected work.'
            : '$name demo ${p['proposal_id']}',
      }, remote: false);
  setUp(() async {
    h = await Harness.create();
    attach();
    final root = await h.run('Initial isolated design');
    await h.completion(root);
    oldDecision = await decision(
      root,
      'Authorize only research tooling assignment A, never future prompt freezes or inference.',
    );
    h.autonomy.enable(
      'demo',
      by: 'Fixture owner',
      objective: 'Complete fixture research preparation',
      scope: 'Routine fixture engineering only; protected operations excluded.',
      fromExecution: root.id,
    );
    var a = await propose(root, oldDecision, 'assignment A tooling', 'edit');
    await action('authorize_proposal_scope', a);
    a = h.automation.read('demo')['planned'] as Map;
    await action('approve_proposal', a);
    final ran = h.manager
        .recent('demo')
        .singleWhere((e) => e.followsExecutionId == root.id);
    await h.manager.waitFor(ran.id, const Duration(seconds: 30));
    await h.completion(ran);
    currentDecision = await decision(
      ran,
      'Authorize only new research prompt freeze assignment B. No inference.',
    );
    plan = await propose(
      ran,
      currentDecision,
      'assignment B prompt freeze',
      'sleep',
    );
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });
  test(
    'approved historical A stays approved while only current B blocks every view',
    () async {
      final old = h.decisions
          .forProject('demo')
          .singleWhere((d) => d['id'] == oldDecision);
      expect(old['state'], 'authorized_by_owner');
      final c = h.automation.continuation.evaluate('demo')!;
      expect(c.blockedBecause, contains(currentDecision));
      expect(c.blockedBecause, isNot(contains(oldDecision)));
      expect(c.pendingDecisions.map((d) => d['id']), [currentDecision]);
      final summary = await h.tool('get_project_summary', {'project': 'demo'});
      expect(
        (summary['automation'] as Map)['why_not_running'],
        isNot(contains(oldDecision)),
      );
      final handoff = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'conversation',
      });
      expect(handoff['action'], 'needs_user');
      expect(handoff['instructions'], contains(currentDecision));
      expect(
        handoff['instructions'],
        isNot(contains('user decision $oldDecision is pending')),
      );
      expect((handoff['continuation'] as Map)['authorized'], false);
      expect(
        (handoff['autonomous_development']
            as Map)['next_cycle_blocked_because'],
        contains(currentDecision),
      );
      expect(
        (handoff['autonomous_development']
            as Map)['independent_routine_work_eligible'],
        true,
      );
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      expect(h.manager.activeFor('demo'), isNull);
    },
  );
  test(
    'historical category overlap is not a new request but explicit uncovered dependency still blocks',
    () {
      final scope = AssignmentScope.fromJson(
        plan['scope'],
        promptSha: plan['sha256'] as String,
      )!.at(follows: plan['follows_execution_id'] as String);
      expect(
        h.decisions.dependencyBlock('demo', scope)!.reason,
        isNot(contains(oldDecision)),
      );
      final explicit = AssignmentScope(
        protectedOperations: {'architecture_change'},
        target: scope.target,
        promptSha: scope.promptSha,
        dependsOn: {oldDecision},
        follows: scope.follows,
      );
      final why = h.decisions.dependencyBlock('demo', explicit)!.reason;
      expect(why, contains(oldDecision));
      expect(why, isNot(contains('$oldDecision is pending')));
      expect(
        h.decisions
            .forProject('demo')
            .singleWhere((d) => d['id'] == oldDecision)['state'],
        'authorized_by_owner',
      );
    },
  );
  test(
    'supported approval of B survives reader restart and produces one successor without reapproving A',
    () async {
      final original = jsonEncode(
        h.decisions
            .forProject('demo')
            .singleWhere((d) => d['id'] == oldDecision),
      );
      await action('authorize_proposal_scope', plan);
      plan = h.automation.read('demo')['planned'] as Map;
      expect(
        h.decisions
            .forProject('demo')
            .singleWhere((d) => d['id'] == currentDecision)['state'],
        'authorized_by_owner',
      );
      h.automation.pause('demo', by: 'Fixture owner');
      await action('approve_proposal', plan);
      await action('approve_proposal', plan);
      expect(h.manager.activeFor('demo'), isNull);
      expect(rec.assess('demo')['state'], 'paused');
      rec.dispose();
      await h.restart();
      attach();
      expect(
        jsonEncode(
          h.decisions
              .forProject('demo')
              .singleWhere((d) => d['id'] == oldDecision),
        ),
        original,
      );
      expect(
        (h.automation.read('demo')['planned'] as Map)['approval'],
        containsPair('state', 'approved'),
      );
      await h.automation.resume(
        'demo',
        by: 'Fixture owner',
        userRequest: 'Fixture owner resumes this test work.',
      );
      expect(rec.assess('demo')['state'], 'ready');
      final ready = await h.tool('get_project_summary', {'project': 'demo'});
      expect((ready['continuation'] as Map)['authorized'], true);
      expect((ready['owner_decisions'] as Map)['pending'], 0);
      await Future.wait([
        rec.reconcile('demo', trigger: 'restart'),
        rec.reconcile('demo', trigger: 'duplicate completion'),
      ]);
      final successor = h.manager
          .recent('demo')
          .where((e) => e.followsExecutionId == plan['follows_execution_id'])
          .toList();
      expect(successor, hasLength(1));
      final current = await h.tool('get_project_summary', {'project': 'demo'});
      expect(
        ((current['execution'] as Map)['active'] as Map)['lifecycle'],
        anyOf('queued', 'running'),
      );
      expect((current['automation'] as Map)['why_not_running'], isNull);
      await rec.reconcile('demo', trigger: 'retry');
      expect(
        h.manager
            .recent('demo')
            .where((e) => e.followsExecutionId == plan['follows_execution_id']),
        hasLength(1),
      );
      expect(h.decisions.open('demo'), isEmpty);
    },
  );
  test(
    'owner stop remains a launch gate after valid current authorization',
    () async {
      await action('authorize_proposal_scope', plan);
      plan = h.automation.read('demo')['planned'] as Map;
      await h.automation.stop('demo', by: 'Fixture owner');
      await action('approve_proposal', plan);
      expect(rec.assess('demo')['state'], 'stopped');
      expect(h.manager.activeFor('demo'), isNull);
      expect(h.decisions.open('demo'), isEmpty);
      rec.dispose();
      await h.restart();
      attach();
      await rec.reconcile('demo', trigger: 'restart while stopped');
      expect(rec.assess('demo')['state'], 'stopped');
      expect(h.manager.activeFor('demo'), isNull);
    },
  );
  test(
    'unrelated approval and stale confirmation never authorize or start B',
    () async {
      OwnerAuthorizations(h.manager).grant(
        'demo',
        operations: {'architecture_change'},
        scope: 'Unrelated exact plan only.',
        userRequest: 'Fixture owner approves unrelated synthetic work.',
        caller: const {'channel': 'local_cli'},
        by: 'Fixture owner',
        planSha: 'f' * 64,
        target: 'unrelated target',
      );
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      await expectLater(
        MonitorOwnerActions(
          h.monitor,
          allowLaunch: true,
          launch: (p, args) async =>
              (await h.tools.runOwnerTask({...args, 'project': p})).structured,
        ).submit('demo', {
          'action': 'approve_proposal',
          'proposal_id': plan['proposal_id'],
          'proposal_version': 'stale',
          'confirmation': 'approve_proposal demo ${plan['proposal_id']}',
        }, remote: false),
        throwsStateError,
      );
      expect(h.manager.activeFor('demo'), isNull);
      expect(h.decisions.open('demo').single['id'], currentDecision);
    },
  );
}
