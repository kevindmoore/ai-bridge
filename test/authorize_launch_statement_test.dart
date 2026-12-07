import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// 2026-11-24 (acme-app): an owner-approved proposal (starts_automatically false, protected operations) started about
/// 70 seconds after authorize_assignment was recorded, and the supervisor had recorded no approval of the exact
/// proposal. The Bridge's records show the start followed the owner's own Approve of that exact proposal in the Monitor
/// (04:49:56.79Z, one second before the launch), not the authorization. These fixtures prove the rule and the plain
/// statement the authorization now returns:
/// - authorize_assignment alone never launches an owner-approved proposal; it says so ("does NOT start yet") and names
///   the approval still needed;
/// - only the owner's approval of that exact proposal starts it;
/// - an autonomous proposal whose only gate was the authorization says plainly that it starts now, and does.
void main() {
  const owner = {
    'authenticated': true,
    'principal': 'test-owner',
    'oauth_client': 'test',
  };
  const target = 'Fixture UI reuse on isolated TEST state; no live activation.';
  const text =
      'Reuse the existing fixture review interface for the queue and one-item detail on isolated TEST state. MODE=edit';
  const scope = {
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

  Future<ToolOutput> call(String name, Map<String, Object?> args) =>
      h.tools.call(name, {'project': 'demo', ...args}, caller: owner);

  /// A reviewed, accepted predecessor within a persistent autonomy effort.
  Future<Execution> reviewed() async {
    final e = await h.run('Prepare the fixture review data MODE=edit');
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'note': 'Independent fixture check of the complete bounded preparation.',
    });
    h.autonomy.enable(
      'demo',
      by: 'fixture owner only',
      objective: 'Fixture review effort',
      scope: 'Ordinary fixture code and tests; protected operations excluded.',
      fromExecution: e.id,
    );
    return e;
  }

  Future<Map<String, Object?>> propose(Execution e, {required bool auto}) =>
      h.tool('propose_next_assignment', {
        'follows_execution_id': e.id,
        'assignment': text,
        'objective': 'Reuse the existing fixture review interface.',
        'acceptance_criteria': 'Reused components, preserved semantics, checks pass.',
        'starts_automatically': auto,
        ...scope,
      });

  Future<ToolOutput> authorize() => call('authorize_assignment', {
    'operations': ['significant_ui_change'],
    'scope': 'Exactly the fixture UI reuse; no live activation.',
    'user_request': 'I approve the fixture UI reuse',
  });

  List<Execution> successors(Execution e) =>
      h.manager.recent('demo', limit: 50).where((x) => x.followsExecutionId == e.id).toList();

  test('authorize_assignment alone never starts an owner-approved proposal, and says so; the owner\'s approval of the '
      'exact proposal starts it', () async {
    final e = await reviewed();
    final p = await propose(e, auto: false);
    final plan = h.automation.read('demo')['planned'] as Map;
    expect(plan['continuation_mode'], 'owner_approved');
    expect(plan['starts_automatically'], false);

    final grant = await authorize();
    expect(grant.structured['launch_after_authorization'], 'waits_for_owner_approval');
    expect(grant.structured['starts_now'], false);
    expect(grant.text, contains('does NOT start yet'));
    expect(grant.text, contains('${p['proposal_id']}'));
    expect(grant.text, isNot(contains('Nothing was started.')));

    // Well past the 70 seconds of the incident in reconciler passes: nothing starts on the authorization alone.
    for (var i = 0; i < 5; i++) {
      await rec.reconcile('demo');
    }
    expect(successors(e), isEmpty, reason: '${rec.assess('demo')}');
    expect(rec.assess('demo')['state'], 'waiting_for_owner');

    await call('submit_assignment_decision', {
      'proposal_id': p['proposal_id'],
      'outcome': 'approve',
      'user_request': 'I approve the fixture UI reuse',
    });
    await rec.reconcile('demo');
    final started = successors(e);
    expect(started, hasLength(1), reason: '${rec.assess('demo')}');
    final approval = (h.automation.read('demo')['planned'] as Map)['approval'] as Map;
    expect(approval['state'], 'approved');
    expect(approval['proposal_id'], p['proposal_id']);
    await h.manager.waitFor(started.single.id, const Duration(seconds: 30));
  });

  test('an autonomous proposal whose only gate is the authorization is told plainly that it starts now, and it does',
      () async {
    final e = await reviewed();
    await propose(e, auto: true);
    expect((h.automation.read('demo')['planned'] as Map)['continuation_mode'], 'autonomous');
    await rec.reconcile('demo');
    expect(successors(e), isEmpty, reason: 'held for its protected operation');

    final grant = await authorize();
    expect(grant.structured['launch_after_authorization'], 'starts_now');
    expect(grant.structured['starts_now'], true);
    expect(grant.text, contains('starts it now'));
    await rec.reconcile('demo');
    final started = successors(e);
    expect(started, hasLength(1), reason: '${rec.assess('demo')}');
    await h.manager.waitFor(started.single.id, const Duration(seconds: 30));
  });

  test('an authorization with no planned assignment is refused and records nothing (unchanged safeguard)', () async {
    final e = await reviewed();
    await expectLater(
      authorize(),
      throwsA(isA<ToolError>().having((x) => x.message, 'message', contains('Nothing was recorded'))),
    );
    expect(successors(e), isEmpty);
  });
}
