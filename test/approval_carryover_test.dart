import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The owner's rule (2026-11-15): "If I ask to make a change, it should not
/// override my approval." An approved plan that ChatGPT re-proposes with
/// edits keeps the owner's approval, and its exact-plan protected
/// authorization, when the edit grows no scope: the same predecessor, review
/// and kind, no added protected operation and the same target. Any growth
/// asks the owner again, and the approval still allows one run.
void main() {
  const owner = {
    'authenticated': true,
    'principal': 'test-owner',
    'oauth_client': 'test',
  };
  const target = 'The fixture review page only; no live activation.';
  const scope = {
    'protected_operations': ['significant_ui_change'],
    'protected_target': target,
  };
  const text = 'Rework the fixture review page layout on isolated TEST state. MODE=edit';
  const edited =
      'Rework the fixture review page layout on isolated TEST state, keeping the existing labels as the owner asked. MODE=edit';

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

  Future<Execution> accepted() async {
    final e = await h.run('Fixture review page groundwork MODE=edit');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'Independent fixture check.',
    });
    return e;
  }

  Future<Map<String, Object?>> propose(
    Execution e, {
    String assignment = text,
    Map<String, Object?> protectedScope = scope,
  }) => h.tool('propose_next_assignment', {
    'follows_execution_id': e.id,
    'assignment': assignment,
    'objective': 'Rework the fixture review page layout.',
    'acceptance_criteria': 'The layout is reworked and the checks pass.',
    'starts_automatically': false,
    ...protectedScope,
  });

  Future<void> authorize() => call('authorize_assignment', {
    'operations': ['significant_ui_change'],
    'target': target,
    'scope': 'Exactly the fixture review page rework.',
    'user_request': 'Rework the review page layout',
  }, caller: owner);

  Future<void> approve(Object? proposal) =>
      call('submit_assignment_decision', {
        'proposal_id': proposal,
        'outcome': 'approve',
        'user_request': 'Rework the review page layout',
      }, caller: owner).then((_) {}, onError: (_) {});

  Map plan() => h.automation.read('demo')['planned'] as Map;
  Map grant() => h.decisions.authorizations.forProject('demo').single;
  String? missing() => h.decisions.authorizations
      .cover(
        'demo',
        AssignmentScope.fromJson(
          plan()['scope'],
          promptSha: plan()['sha256'] as String,
        )!.at(
          follows: plan()['follows_execution_id'] as String?,
          kind: '${plan()['continuation_kind']}',
        ),
      )
      .missing;
  List<Execution> successors(Execution e) => h.manager
      .recent('demo', limit: 50)
      .where((x) => x.followsExecutionId == e.id)
      .toList();

  /// Approved and authorized, held by a pause so the edit happens before any
  /// launch.
  Future<(Execution, Map<String, Object?>)> approvedPlan() async {
    final e = await accepted();
    await h.call('pause_automation', {'project': 'demo'});
    final p = await propose(e);
    await authorize();
    await approve(p['proposal_id']);
    expect((plan()['approval'] as Map)['state'], 'approved');
    expect(missing(), isNull);
    expect(successors(e), isEmpty);
    return (e, p);
  }

  test('an edit within the approved scope keeps the approval and the '
      'protected authorization, and launches exactly once', () async {
    final (e, first) = await approvedPlan();
    final next = await propose(e, assignment: edited);
    expect(next['proposal_id'], isNot(first['proposal_id']));
    final approval = plan()['approval'] as Map;
    expect(approval['state'], 'approved');
    expect(approval['carried_from'], first['proposal_id']);
    expect(approval['proposal_id'], next['proposal_id']);
    expect(missing(), isNull, reason: 'the authorization carried too');
    final carried = (grant()['carried_plans'] as List).single as Map;
    expect(carried['plan_sha256'], next['sha256']);
    expect(carried['from_plan_sha256'], first['sha256']);
    expect(grant()['plan_sha256'], first['sha256'], reason: 'grant unchanged');

    await h.tool('resume_automation', {
      'project': 'demo',
      'user_request': 'Go ahead with the edited plan.',
    });
    await rec.reconcile('demo');
    await rec.reconcile('demo');
    expect(successors(e), hasLength(1));
    final run = successors(e).single;
    await h.manager.waitFor(run.id, const Duration(seconds: 30));
    expect(run.promptSha256, next['sha256']);
    expect((grant()['executions'] as List), hasLength(1));
    await rec.reconcile('demo');
    expect(successors(e), hasLength(1), reason: 'one approval, one run');
  });

  test('an edit that adds a protected operation asks the owner again',
      () async {
    final (e, _) = await approvedPlan();
    await propose(
      e,
      assignment: edited,
      protectedScope: {
        'protected_operations': ['significant_ui_change', 'schema_migration'],
        'protected_target': target,
      },
    );
    expect(plan()['approval'], {'state': 'pending'});
    expect(missing(), isNotNull);
    expect(grant()['carried_plans'], isNull);
  });

  test('an edit that changes the protected target asks the owner again',
      () async {
    final (e, _) = await approvedPlan();
    await propose(
      e,
      assignment: edited,
      protectedScope: {
        'protected_operations': ['significant_ui_change'],
        'protected_target': 'Every page of the fixture site.',
      },
    );
    expect(plan()['approval'], {'state': 'pending'});
    expect(missing(), isNotNull);
    expect(grant()['carried_plans'], isNull);
  });

  test('an edit that changes what gates the plan (a decision-independence '
      'claim) asks the owner again', () async {
    final (e, _) = await approvedPlan();
    await propose(
      e,
      assignment: edited,
      protectedScope: {
        ...scope,
        'independent_of_decisions': ['dec-some-pending-decision'],
      },
    );
    expect(plan()['approval'], {'state': 'pending'});
    expect(grant()['carried_plans'], isNull);
  });

  test('an edit of an approved unprotected plan keeps the approval', () async {
    final e = await accepted();
    await h.call('pause_automation', {'project': 'demo'});
    final p = await propose(e, protectedScope: const {});
    await approve(p['proposal_id']);
    expect((plan()['approval'] as Map)['state'], 'approved');
    await propose(e, assignment: edited, protectedScope: const {});
    expect((plan()['approval'] as Map)['state'], 'approved');
    expect((plan()['approval'] as Map)['carried_from'], p['proposal_id']);
  });

  test('a plan that was never approved, or was rejected, carries nothing',
      () async {
    final e = await accepted();
    await h.call('pause_automation', {'project': 'demo'});
    await propose(e, protectedScope: const {});
    await propose(e, assignment: edited, protectedScope: const {});
    expect(plan()['approval'], {'state': 'pending'});
    await call('submit_assignment_decision', {
      'proposal_id': plan()['proposal_id'],
      'outcome': 'reject',
      'user_request': 'Not this version of the page rework.',
    }, caller: owner);
    await propose(
      e,
      assignment: '$edited Third version.',
      protectedScope: const {},
    );
    expect(plan()['approval'], {'state': 'pending'});
  });
}
