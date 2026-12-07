import 'dart:convert';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The Acme App record 7452 stall: the owner approved a Section B decision (a decision-scoped grant), the Bridge bound
/// the first assignment to it and launched it, its independent review asked for a correction, and the reviewer saved
/// that correction naming the same grant (`starts_automatically`). The binding check knew only "the one assignment
/// that follows the decision's own review", so the correction of work launched under the grant was refused on every
/// pass, and the project read "Waiting for the owner" with no owner decision open.
///
/// A correction of work launched under the grant is the same approved work: it is verified against the decision,
/// linked to the exact proposal and launched once, with no new approval, command or chat message. A correction that
/// exceeds the decision names the difference and the decision the owner must make. The Monitor and the connector
/// report the same state at each step.
void main() {
  late Harness h;
  late ProjectSummaries summaries;
  ContinuationReconciler? reconciler;
  var failNextRecordRead = false;
  const reason = 'The same-tree architecture guard comparison found one new violation.';
  const operation =
      'Authorize one non-shipping Section B implementation and validation for record 7452 only: typed procedure scope, '
      'minimal reviewed-proposition matching and claim coverage, fixture-only validation. No production deployment.';
  const firstTarget = 'One non-shipping Section B implementation and validation for record 7452, exactly as authorized.';
  // The correction's target is worded differently by the reviewer; the decision, not the wording, is the scope.
  const correctionTarget =
      'Non-shipping Section B implementation and validation for record 7452 only: typed procedure alignment and '
      'fixture-only validation under the approved decision.';
  const monitorCaller = {'channel': 'monitor', 'authenticated': true, 'access': 'remote'};

  setUp(() async {
    h = await Harness.create();
    failNextRecordRead = false;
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

  ContinuationReconciler rec() {
    if (reconciler != null) return reconciler!;
    final r = reconciler = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: (e) {
        if (failNextRecordRead) {
          failNextRecordRead = false;
          throw const FileSystemFault('completion record briefly unreadable');
        }
        return h.store.read(e);
      },
      launch: (p, args) async => '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    summaries = ProjectSummaries(h.manager, automation: h.automation, recordOf: h.store.read, reconciler: r);
    h.tools.review!.summaries = summaries;
    h.monitor.summaries = summaries;
    return r;
  }

  List<Execution> successors(Execution e) =>
      h.manager.recent(e.projectId).where((x) => x.followsExecutionId == e.id).toList();

  List bindings(String authId) =>
      h.decisions.authorizations.forProject('demo').firstWhere((a) => a['id'] == authId)['bindings'] as List? ??
      const [];

  MonitorOwnerActions actions() => MonitorOwnerActions(h.monitor, allowLaunch: true);

  /// What each surface shows now: the reconciler's pass, the connector's summary and the Monitor's summary and
  /// proposal control. They must agree.
  Future<Map<String, Object?>> surfaces() async {
    rec();
    final pass = rec().assess('demo');
    final connector = await h.tool('get_project_summary', {'project': 'demo'});
    final monitor = summaries.summary('demo');
    final control = actions().overview().firstWhere((p) => p['project'] == 'demo');
    final c = connector['automation'] as Map, m = monitor['automation'] as Map;
    expect(c['continuation_state'], pass['state'], reason: jsonEncode(pass));
    expect(m['continuation_state'], c['continuation_state']);
    expect(m['next_actor'], c['next_actor']);
    expect(monitor['headline'], connector['headline']);
    expect(c['next_actor'], pass['next_actor']);
    return {
      'state': pass['state'],
      'blocked_by': pass['blocked_by'],
      'next_actor': pass['next_actor'],
      'reason': pass['reason'],
      'headline': connector['headline'],
      'owner_decisions': (connector['owner_decisions'] as Map)['pending'],
      'proposal_next': (control['proposal_approval'] as Map?)?['next'],
    };
  }

  Future<(Execution, String)> approvedDecision() async {
    final e = await h.run('Disposable Section B scoping work.');
    await h.completion(e);
    final review = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'architecture_concerns': true,
      'user_decision_required': true,
      'decision_kind': 'protected_operation',
      'decision_blocks': ['architecture_change'],
      'decision_operation': operation,
      'note': reason,
      'open_issues': [reason],
    });
    final id = review['decision_id'] as String;
    final center = OwnerDecisionCenter(h.decisions);
    final d = center.get('demo', id)!;
    final action = (d['actions'] as List).cast<Map>().firstWhere((a) => a['outcome'] == 'approve');
    center.submit(
      'demo',
      id,
      outcome: 'approve',
      expectedVersion: '${d['version']}',
      userRequest: 'Confirmed in the Bridge Monitor: authorize exactly this operation.',
      caller: monitorCaller,
      source: 'monitor',
      requestId: 'fixture-approve',
      confirmation: '${action['confirmation']}',
    );
    return (e, '${h.decisions.authorizations.forDecision('demo', id)!['id']}');
  }

  Future<Map<String, Object?>> propose(
    Execution follows,
    String authId, {
    required String assignment,
    required String target,
    List<String> operations = const ['architecture_change'],
    List<String> dependsOn = const [],
  }) => h.tool('propose_next_assignment', {
    'project': 'demo',
    'follows_execution_id': follows.id,
    'assignment': assignment,
    'objective': 'Finish validating the approved, non-shipping record 7452 path',
    'acceptance_criteria': 'The complete answer passes; the architecture guard shows no new violation.',
    'continuation_kind': 'correction',
    'correction_reason': reason,
    'protected_operations': operations,
    'protected_target': target,
    'owner_authorization_id': authId,
    'depends_on_decisions': dependsOn,
  });

  /// The first assignment under the grant ran and its review asks for a correction; returns that execution.
  Future<(Execution, String, String)> correctionDue() async {
    h.autonomy.enable('demo', by: 'test');
    final (e, authId) = await approvedDecision();
    await propose(e, authId, assignment: 'Implement the typed Section B path for 7452. MODE=edit', target: firstTarget);
    await rec().reconcile('demo');
    final first = successors(e).single;
    await h.manager.waitFor(first.id, const Duration(seconds: 30));
    await h.completion(h.manager.get(first.id)!);
    await h.tool('set_review_status', {
      'execution_id': first.id,
      'status': 'needs_correction',
      'acceptance_met': false,
      'note': reason,
      'open_issues': [reason],
    });
    final decisionId = '${h.decisions.authorizations.forProject('demo').firstWhere((a) => a['id'] == authId)['decision_id']}';
    return (h.manager.get(first.id)!, authId, decisionId);
  }

  test('the reported case: a correction saved after review binds the existing grant and starts exactly one successor, '
      'on its own, with the Monitor and the connector agreeing at each step', () async {
    final (first, authId, decisionId) = await correctionDue();
    expect(bindings(authId), hasLength(1));
    // Saved: the Bridge checks the existing approval. Nothing is asked of the owner.
    await propose(
      first,
      authId,
      assignment: 'Continue the same Section B experiment from the retained changes; remove the new guard finding. MODE=edit',
      target: correctionTarget,
      dependsOn: [decisionId],
    );
    final before = await surfaces();
    expect(before['state'], 'checking_approval', reason: jsonEncode(before));
    expect(before['blocked_by'], 'approval_check');
    expect(before['next_actor'], 'bridge');
    expect(before['owner_decisions'], 0);
    expect(before['headline'], isNot(contains('Waiting for the owner')));
    expect(before['headline'], contains('Checking the existing owner approval'));
    expect((before['proposal_next'] as Map)['actor'], 'bridge');
    expect((before['proposal_next'] as Map)['text'], contains('no owner action is needed'));
    expect(successors(first), isEmpty);

    expect(successors(first), isEmpty);
    await rec().reconcile('demo', trigger: 'scan');
    expect(successors(first), hasLength(1), reason: jsonEncode(rec().read('demo')));
    expect(bindings(authId), hasLength(2));
    final b = bindings(authId).last as Map;
    expect(b['follows_execution_id'], first.id);
    expect(b['by'], containsPair('channel', 'bridge_reconciler'));
    final running = await surfaces();
    expect(const ['queued', 'running', 'finalizing'], contains(running['state']), reason: jsonEncode(running));
    expect(running['owner_decisions'], 0);

    final second = successors(first).single;
    await h.manager.waitFor(second.id, const Duration(seconds: 30));
    final uses = h.decisions.authorizations.forProject('demo').firstWhere((a) => a['id'] == authId)['executions'] as List;
    expect([for (final u in uses) (u as Map)['id']], [first.id, second.id]);
    expect((uses.last as Map)['via'], 'decision');
    // The grant's own scope and the owner's decision are unchanged; no new approval was recorded.
    final grant = h.decisions.authorizations.forProject('demo').firstWhere((a) => a['id'] == authId);
    expect(grant['state'], 'granted');
    expect(grant['decision_id'], decisionId);
    expect(h.decisions.authorizations.forProject('demo'), hasLength(1));
  });

  test('saving the correction is itself the trigger: a running reconciler links and launches it without a scan', () async {
    final (first, authId, _) = await correctionDue();
    rec().start(interval: const Duration(days: 1));
    await rec().reconcile('demo', trigger: 'settle');
    expect(successors(first), isEmpty);
    await propose(first, authId, assignment: 'Correct the guard finding. MODE=edit', target: correctionTarget);
    for (var i = 0; i < 600 && successors(first).isEmpty; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(successors(first), hasLength(1), reason: jsonEncode(rec().read('demo')));
    expect(((rec().read('demo')['launches'] as List).last as Map)['trigger'], 'automation_change');
    expect(bindings(authId), hasLength(2));
  });

  test('duplicate events bind once and start one successor', () async {
    final (first, authId, _) = await correctionDue();
    await propose(first, authId, assignment: 'Correct the guard finding. MODE=edit', target: correctionTarget);
    await Future.wait([
      for (var i = 0; i < 4; i++) rec().reconcile('demo', trigger: 'duplicate-$i'),
      rec().reconcileAll('scan'),
    ]);
    await rec().reconcile('demo');
    expect(bindings(authId), hasLength(2));
    expect(successors(first), hasLength(1));
  });

  test('restart recovery: a link recorded before an interruption launches once after restart; a later restart adds nothing',
      () async {
    final (first, authId, _) = await correctionDue();
    await propose(first, authId, assignment: 'Correct the guard finding. MODE=edit', target: correctionTarget);
    // Interrupted after the link was recorded and before the launch.
    h.decisions.autoBindDecisionProposals('demo');
    expect(bindings(authId), hasLength(2));
    expect(successors(first), isEmpty);
    reconciler?.dispose();
    reconciler = null;
    await h.restart();
    final after = await surfaces();
    expect(after['state'], 'ready', reason: jsonEncode(after));
    expect(after['next_actor'], 'bridge');
    await rec().reconcile('demo', trigger: 'start');
    expect(successors(first), hasLength(1));
    await h.manager.waitFor(successors(first).single.id, const Duration(seconds: 30));
    reconciler?.dispose();
    reconciler = null;
    await h.restart();
    await rec().reconcile('demo', trigger: 'start');
    expect(successors(first), hasLength(1));
    expect(bindings(authId), hasLength(2));
  });

  test('a transient reconciliation failure reads as an internal error, never as the owner, and the next pass recovers',
      () async {
    final (first, authId, _) = await correctionDue();
    await propose(first, authId, assignment: 'Correct the guard finding. MODE=edit', target: correctionTarget);
    failNextRecordRead = true;
    final failed = await rec().reconcile('demo');
    expect(failed['state'], 'blocked', reason: jsonEncode(failed));
    expect(failed['blocked_by'], 'internal_error');
    expect(failed['next_actor'], 'bridge');
    expect('${failed['reason']}', contains('completion record briefly unreadable'));
    expect(successors(first), isEmpty);
    await rec().reconcile('demo', trigger: 'scan');
    expect(successors(first), hasLength(1));
    expect(bindings(authId), hasLength(2));
  });

  test('a correction beyond the decision names the scope difference and the decision the owner must make', () async {
    final (first, authId, _) = await correctionDue();
    await propose(
      first,
      authId,
      assignment: 'Correct the guard finding and migrate the schema. MODE=edit',
      target: correctionTarget,
      operations: const ['architecture_change', 'schema_migration'],
    );
    await rec().reconcile('demo');
    await rec().reconcile('demo');
    expect(successors(first), isEmpty);
    expect(bindings(authId), hasLength(1));
    final s = await surfaces();
    expect(s['state'], 'waiting_for_owner', reason: jsonEncode(s));
    expect(s['next_actor'], 'owner');
    expect('${s['reason']}', allOf(contains('adds schema_migration'), contains('Owner decision needed')));
    final next = s['proposal_next'] as Map;
    expect(next['actor'], 'owner');
    expect(next['action'], 'authorize_and_approve_proposal');
    expect('${next['scope_difference']}', contains('schema_migration'));
    expect('${next['owner_decision']}', contains('authorize schema_migration'));
  });
}

class FileSystemFault implements Exception {
  const FileSystemFault(this.message);
  final String message;
  @override
  String toString() => message;
}
