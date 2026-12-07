import 'dart:convert';
import 'package:test/test.dart';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'support_review.dart';

void main() {
  late Harness h;
  late Execution root;
  late Map plan, grant;
  late String decision;
  late ContinuationReconciler rec;
  const target =
      'Isolated fixture research builder only; no inference or production adoption';
  setUp(() async {
    h = await Harness.create();
    root = await h.run('Independent fixture design');
    await h.completion(root);
    final review = await h.tool('set_review_status', {
      'execution_id': root.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'user_decision_required': true,
      'decision_kind': 'protected_operation',
      'decision_blocks': ['architecture_change'],
      'decision_operation':
          'Authorize exactly this isolated research builder and its focused tests, without inference or production changes. ${List.filled(10, 'Keep the exact independent review scope and preserve every protected limit.').join(' ')} END-OF-AUTHORITATIVE-OPERATION',
    });
    decision = review['decision_id'] as String;
    plan = await h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': root.id,
      'assignment':
          'Implement only the complete isolated fixture builder with synthetic checks; no inference or production change. MODE=sleep',
      'objective': 'Deliver isolated fixture builder',
      'acceptance_criteria': 'Focused tests preserve every safety boundary.',
      'protected_operations': ['architecture_change'],
      'protected_target': target,
      'depends_on_decisions': [decision],
      'continuation_mode': 'owner_approved',
    });
    plan = h.automation.read('demo')['planned'] as Map;
    grant = OwnerAuthorizations(h.manager).grant(
      'demo',
      operations: {'architecture_change'},
      scope: 'Exact fixture builder assignment only, without inference.',
      userRequest:
          'The fixture owner explicitly authorizes the exact research builder scope.',
      caller: const {'channel': 'local_cli'},
      by: 'Fixture owner',
      planSha: plan['sha256'] as String,
      target: target,
    );
    h.automation.decideProposal(
      'demo',
      plan['proposal_id'] as String,
      outcome: 'approve',
      userRequest: 'The fixture owner approves this complete exact assignment.',
      caller: const {'channel': 'local_cli'},
      requestVersion: canonicalSha256(plan),
    );
    plan = h.automation.read('demo')['planned'] as Map;
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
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
    h.monitor.reconciler = rec;
    h.tools.review!.reconciler = rec;
  });
  tearDown(() async {
    rec.dispose();
    await h.shutdown();
    h.dispose();
  });
  Map preview() => h.decisions.previewAssignmentAuthorization(
    'demo',
    plan['proposal_id'] as String,
    grant['id'] as String,
  );
  Map link(Map p, {String id = 'fixture-link'}) =>
      h.decisions.linkAssignmentAuthorization(
        'demo',
        plan['proposal_id'] as String,
        grant['id'] as String,
        expectedPreview: p['preview_identity'] as String,
        auditId: id,
        caller: const {'channel': 'local_cli'},
      );
  test(
    'saved exact authorization and approved assignment repair their dependency then launch exactly one successor',
    () async {
      final originalApproval = jsonEncode(plan['approval']),
          originalGrant = jsonEncode(
            OwnerAuthorizations(h.manager).forProject('demo'),
          );
      expect(rec.assess('demo')['state'], 'waiting_for_owner');
      final p = preview();
      link(p);
      final d = h.decisions
          .forProject('demo')
          .singleWhere((d) => d['id'] == decision);
      expect(d['state'], 'authorized_by_owner');
      expect(d['authorization_scope'], 'exact_assignment');
      expect(d['state'], isNot('completed'));
      expect(
        jsonEncode((h.automation.read('demo')['planned'] as Map)['approval']),
        originalApproval,
      );
      expect(
        jsonEncode(OwnerAuthorizations(h.manager).forProject('demo')),
        originalGrant,
      );
      await Future.wait([
        rec.reconcile('demo', trigger: 'approved recovery'),
        rec.reconcile('demo', trigger: 'duplicate recovery'),
      ]);
      final successors = h.manager
          .recent('demo')
          .where((e) => e.followsExecutionId == root.id)
          .toList();
      expect(successors, hasLength(1));
      while (successors.single.pid == null &&
          isActive(successors.single.state)) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(successors.single.pid, isNotNull);
      expect(successors.single.promptSha256, plan['sha256']);
      expect(link(p)['unchanged'], true);
    },
  );
  test(
    'linked grant cannot authorize a different hash target or dependency and revocation still blocks',
    () {
      link(preview());
      final good = AssignmentScope.fromJson(
        plan['scope'],
        promptSha: plan['sha256'] as String,
      )!.at(follows: root.id);
      expect(h.decisions.dependencyBlock('demo', good), isNull);
      for (final scope in [
        AssignmentScope(
          protectedOperations: {'architecture_change'},
          target: target,
          promptSha: 'a' * 64,
          dependsOn: {decision},
          follows: root.id,
        ),
        AssignmentScope(
          protectedOperations: {'architecture_change'},
          target: 'Another target',
          promptSha: plan['sha256'] as String,
          dependsOn: {decision},
          follows: root.id,
        ),
      ]) {
        expect(h.decisions.dependencyBlock('demo', scope), isNotNull);
      }
      OwnerAuthorizations(h.manager).revoke(
        'demo',
        grant['id'] as String,
        userRequest: 'The fixture owner revokes this permission.',
        caller: const {'channel': 'local_cli'},
        by: 'Fixture owner',
      );
      expect(h.decisions.dependencyBlock('demo', good), isNotNull);
    },
  );
  test(
    'mismatched authorization stale preview and changed review are refused',
    () async {
      final p = preview();
      expect(
        () => h.decisions.previewAssignmentAuthorization(
          'demo',
          plan['proposal_id'] as String,
          'not-the-grant',
        ),
        throwsStateError,
      );
      expect(
        () => h.decisions.linkAssignmentAuthorization(
          'demo',
          plan['proposal_id'] as String,
          grant['id'] as String,
          expectedPreview: 'stale',
          auditId: 'wrong',
          caller: const {'channel': 'local_cli'},
        ),
        throwsStateError,
      );
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'open_issues': [
          'A changed independent review invalidates the saved confirmation.',
        ],
      });
      expect(() => link(p), throwsStateError);
    },
  );
  test(
    'returning to an approved item reuses approval and reconciles instead of another consent',
    () async {
      final actions = MonitorOwnerActions(
        h.monitor,
        allowLaunch: true,
        launch: (p, args) async =>
            (await h.tools.runOwnerTask({...args, 'project': p})).structured,
      );
      final body = {
        'action': 'approve_proposal',
        'proposal_id': plan['proposal_id'],
        'proposal_version': canonicalSha256(plan),
        'confirmation': 'approve_proposal demo ${plan['proposal_id']}',
      };
      final results = await Future.wait([
        actions.submit('demo', body, remote: false),
        actions.submit('demo', body, remote: false),
      ]);
      expect(
        results.any((r) => ['queued', 'running'].contains(r['launch_state'])),
        true,
      );
      expect(
        h.manager.recent('demo').where((e) => e.followsExecutionId == root.id),
        hasLength(1),
      );
      expect(OwnerAuthorizations(h.manager).forProject('demo'), hasLength(1));
    },
  );
  test(
    'long operation text remains authoritative and is not persisted as a clipped label',
    () {
      final d = h.decisions
          .forProject('demo')
          .singleWhere((d) => d['id'] == decision);
      expect('${d['operation']}', endsWith('END-OF-AUTHORITATIVE-OPERATION'));
      expect('${d['operation']}'.length, greaterThan(500));
    },
  );
}
