import 'dart:convert';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_owner_actions.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The Acme App 2c3d1b stall (2026-11-18): a routine correction of work launched under a decision-scoped owner grant was
/// published with `protected_operations_excluded`, no protected operation, and the grant's `owner_authorization_id`.
/// The launch refuses a link that covers nothing; republishing without the id returned the same proposal, because the
/// scope retained for that exact text restated the link, and the Bridge's remedy ("republish") could not change it.
///
/// Supported semantics (docs/PROPOSAL_AUTHORITY_LINKAGE.md): omission keeps the retained link; another id replaces it;
/// `release_owner_authorization_id` with the exact linked id removes it, only from routine work, as a new proposal that
/// keeps the replaced one, its approvals, the grant and every review and report. Publication, handoff, Monitor and
/// launch read one eligibility, and the proposal is never reported launchable while launch would refuse its link.
void main() {
  late Harness h;
  late ProjectSummaries summaries;
  ContinuationReconciler? reconciler;
  const reason = 'The same-tree architecture guard comparison found one new violation.';
  const operation =
      'Authorize one non-shipping Section B implementation and validation for record 7452 only: typed procedure scope, '
      'minimal reviewed-proposition matching and claim coverage, fixture-only validation. No production deployment.';
  const target = 'One non-shipping Section B implementation and validation for record 7452, exactly as authorized.';
  const routine = 'Finalize the completed experiment evidence and closeout package; no protected work. MODE=edit';
  const monitorCaller = {'channel': 'monitor', 'authenticated': true, 'access': 'remote'};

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

  ContinuationReconciler rec() {
    if (reconciler != null) return reconciler!;
    final r = reconciler = ContinuationReconciler(
      h.manager,
      automation: h.automation,
      recordOf: h.store.read,
      launch: (p, args) async => '${(await h.tools.call('run_claude_task', args)).structured['execution_id']}',
    );
    summaries = ProjectSummaries(h.manager, automation: h.automation, recordOf: h.store.read, reconciler: r);
    h.tools.review!.summaries = summaries;
    h.monitor.summaries = summaries;
    return r;
  }

  List<Execution> successors(Execution e) =>
      h.manager.recent(e.projectId).where((x) => x.followsExecutionId == e.id).toList();
  Map<String, Object?> grant(String id) =>
      h.decisions.authorizations.forProject('demo').firstWhere((a) => a['id'] == id);
  Map<String, Object?> control() => h.automation.read('demo');
  Map<String, Object?> planned() => (control()['planned'] as Map).cast<String, Object?>();

  Future<String> refusal(Map<String, Object?> args) async {
    try {
      await h.tool('propose_next_assignment', args);
    } on ToolError catch (e) {
      return e.message;
    }
    fail('expected the publication to be refused: ${jsonEncode(args)}');
  }

  /// Every surface's answer: the reconciler's pass, the connector's and the Monitor's summaries, the Monitor's proposal
  /// control and the reviewer handoff. They must agree.
  Future<Map<String, Object?>> surfaces() async {
    final pass = rec().assess('demo');
    final connector = await h.tool('get_project_summary', {'project': 'demo'});
    final monitor = summaries.summary('demo');
    final proposal = MonitorOwnerActions(h.monitor, allowLaunch: true).overview().firstWhere((p) => p['project'] == 'demo');
    final handoff = await h.tool('get_pending_handoff', {'project': 'demo', 'source': 'conversation'});
    final c = connector['automation'] as Map, m = monitor['automation'] as Map;
    expect(c['continuation_state'], pass['state'], reason: jsonEncode(pass));
    expect(m['continuation_state'], c['continuation_state']);
    expect(m['next_actor'], c['next_actor']);
    expect(c['next_actor'], pass['next_actor']);
    final hp = ((handoff['continuation'] as Map?)?['planned'] as Map?) ?? const {};
    return {
      'state': pass['state'],
      'blocked_by': pass['blocked_by'],
      'next_actor': pass['next_actor'],
      'reason': pass['reason'],
      'owner_decisions': (connector['owner_decisions'] as Map)['pending'],
      'proposal_next': (proposal['proposal_approval'] as Map?)?['next'],
      'handoff_eligible': hp['eligible'],
      'handoff_blocked': hp['launch_blocked_because'],
    };
  }

  /// The `propose_next_assignment` arguments of a correction of [follows].
  Map<String, Object?> correction(
    Execution follows,
    String assignment, {
    List<String> operations = const [],
    String? authId,
    String? release,
    bool excluded = false,
  }) => {
    'project': 'demo',
    'follows_execution_id': follows.id,
    'assignment': assignment,
    'objective': 'Correct the reviewed Section B findings',
    'acceptance_criteria': 'The complete answer passes; the architecture guard shows no new violation.',
    'continuation_kind': 'correction',
    'correction_reason': reason,
    if (excluded) 'protected_operations_excluded': true,
    if (operations.isNotEmpty) ...{'protected_operations': operations, 'protected_target': target},
    'owner_authorization_id': ?authId,
    'release_owner_authorization_id': ?release,
  };

  /// The owner approves a decision-scoped grant, the Bridge binds and launches the first protected assignment under it,
  /// and that work's independent review asks for a correction. Returns (that work, grant id, decision id).
  Future<(Execution, String, String)> protectedWorkNeedsCorrection() async {
    h.autonomy.enable('demo', by: 'test');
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
    final decisionId = review['decision_id'] as String;
    final center = OwnerDecisionCenter(h.decisions);
    final d = center.get('demo', decisionId)!;
    final action = (d['actions'] as List).cast<Map>().firstWhere((a) => a['outcome'] == 'approve');
    center.submit(
      'demo',
      decisionId,
      outcome: 'approve',
      expectedVersion: '${d['version']}',
      userRequest: 'Confirmed in the Bridge Monitor: authorize exactly this operation.',
      caller: monitorCaller,
      source: 'monitor',
      requestId: 'fixture-approve',
      confirmation: '${action['confirmation']}',
    );
    final authId = '${h.decisions.authorizations.forDecision('demo', decisionId)!['id']}';
    await h.tool('propose_next_assignment', correction(e, 'Implement the typed Section B path for 7452. MODE=edit',
        operations: const ['architecture_change'], authId: authId));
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
    expect(grant(authId)['bindings'], hasLength(1));
    return (h.manager.get(first.id)!, authId, decisionId);
  }

  test('the reported sequence: an obsolete link reads as the reviewer\'s to remove, omission keeps it, and the release '
      'publishes a routine correction that launches once under standing routine authority', () async {
    final (first, authId, decisionId) = await protectedWorkNeedsCorrection();
    final grantBefore = canonicalSha256(grant(authId));
    final reviewBefore = canonicalSha256(h.store.reviewOf(first));
    final decisionBefore = canonicalSha256(OwnerDecisionCenter(h.decisions).get('demo', decisionId)!['state']);

    // 1. Published as in the live case: routine, excluded, still naming the grant.
    final published = await h.tool('propose_next_assignment', correction(first, routine, authId: authId, excluded: true));
    final stale = '${published['proposal_id']}';
    expect(published['launch_eligible'], isFalse, reason: 'never reported launchable while launch refuses its link');
    expect('${published['launch_blocked_because']}', contains('release_owner_authorization_id "$authId"'));
    await rec().reconcile('demo');
    expect(successors(first), isEmpty);
    final blocked = await surfaces();
    expect(blocked['state'], 'blocked', reason: jsonEncode(blocked));
    expect(blocked['blocked_by'], 'authority_link_obsolete');
    expect(blocked['next_actor'], 'chatgpt', reason: 'not an owner question');
    expect(blocked['owner_decisions'], 0);
    expect(blocked['handoff_eligible'], isFalse);
    expect('${blocked['handoff_blocked']}', contains('release_owner_authorization_id'));
    final next = blocked['proposal_next'] as Map;
    expect(next['actor'], 'chatgpt');
    expect(next['blocked_by'], 'authority_link_obsolete');
    expect(next['release_owner_authorization_id'], authId);
    // The same refusal at launch, with the same remedy.
    final launch = await h.tools.call('run_claude_task', {'project': 'demo', 'proposal_id': stale}).then<Object>((o) => o, onError: (Object e) => e);
    expect('$launch', contains('release_owner_authorization_id'));
    expect(successors(first), isEmpty);

    // 2. Omitting the id restates the link retained for this exact text: the same proposal, as documented.
    final omitted = await h.tool('propose_next_assignment', correction(first, routine, excluded: true));
    expect(omitted['proposal_id'], stale);
    expect((planned()['scope'] as Map)['owner_authorization_id'], authId);

    // 3. The supported replacement: a new proposal without the link, evaluated as routine work.
    final replaced = await h.tool('propose_next_assignment', correction(first, routine, release: authId, excluded: true));
    final fresh = '${replaced['proposal_id']}';
    expect(fresh, isNot(stale));
    expect((planned()['scope'] as Map)['owner_authorization_id'], isNull);
    expect((planned()['authority_release'] as Map)['replaces_proposal_id'], stale);
    expect(replaced['launch_eligible'], isTrue, reason: jsonEncode(replaced['continuation']));
    final ready = await surfaces();
    expect(ready['blocked_by'], isNull, reason: jsonEncode(ready));
    expect(ready['handoff_eligible'], isTrue);
    expect(ready['owner_decisions'], 0);

    await rec().reconcile('demo');
    final routineRun = successors(first).single;
    expect(routineRun.promptSha256, planned()['sha256']);
    await h.manager.waitFor(routineRun.id, const Duration(seconds: 30));
    // Routine: no binding, no use of the grant, no new authorization.
    expect(grant(authId)['bindings'], hasLength(1));
    expect([for (final u in grant(authId)['executions'] as List) (u as Map)['id']], isNot(contains(routineRun.id)));
    expect(h.decisions.authorizations.forProject('demo'), hasLength(1));

    // 7. History: the replaced proposal as published, the grant, the review and the decision unchanged.
    final history = (control()['proposal_history'] as List).cast<Map>();
    final old = history.lastWhere((p) => p['proposal_id'] == stale);
    expect((old['scope'] as Map)['owner_authorization_id'], authId);
    expect(old['protected_operations_excluded'], isTrue);
    expect(canonicalSha256(grant(authId)), grantBefore);
    expect(canonicalSha256(h.store.reviewOf(first)), reviewBefore);
    expect(canonicalSha256(OwnerDecisionCenter(h.decisions).get('demo', decisionId)!['state']), decisionBefore);
    expect(h.store.read(first)?['review'], isNotNull);
  });

  test('repeated publication is idempotent in each form, and a release is exact', () async {
    final (first, authId, _) = await protectedWorkNeedsCorrection();
    final a = await h.tool('propose_next_assignment', correction(first, routine, authId: authId));
    final again = await h.tool('propose_next_assignment', correction(first, routine, authId: authId));
    expect(again['proposal_id'], a['proposal_id']);
    final historyBefore = (control()['proposal_history'] as List).length;

    expect(await refusal(correction(first, routine, release: 'auth-demo-other')),
        allOf(contains('is not the authorization this assignment text is linked to'), contains(authId)));
    expect(await refusal(correction(first, routine, release: authId, authId: authId)), contains('not both'));
    expect(planned()['proposal_id'], a['proposal_id'], reason: 'a refused publication writes nothing');

    final r1 = await h.tool('propose_next_assignment', correction(first, routine, release: authId));
    final r2 = await h.tool('propose_next_assignment', correction(first, routine, release: authId));
    expect(r2['proposal_id'], r1['proposal_id'], reason: 'repeating the release returns that proposal');
    expect((control()['proposal_history'] as List).length, historyBefore + 1);
    // A release of text that names nothing is refused unless it is that same release.
    expect(await refusal(correction(first, 'Another routine correction of the same findings. MODE=edit', release: authId)),
        contains('it names none'));
    expect(planned()['proposal_id'], r1['proposal_id']);
  });

  test('a protected correction keeps its exact approval: it cannot be released, and it binds and launches once', () async {
    final (first, authId, _) = await protectedWorkNeedsCorrection();
    const text = 'Correct the guard finding inside the approved architecture change. MODE=edit';
    await h.tool('propose_next_assignment', correction(first, text, operations: const ['architecture_change'], authId: authId));
    final id = planned()['proposal_id'];
    // Declared again as routine, the same text keeps its retained protected declaration, so the release is refused.
    expect(await refusal(correction(first, text, release: authId)),
        allOf(contains('cannot be released'), contains('architecture_change')));
    expect(planned()['proposal_id'], id);
    expect((planned()['scope'] as Map)['owner_authorization_id'], authId);
    await rec().reconcile('demo');
    expect(successors(first), hasLength(1));
    expect(grant(authId)['bindings'], hasLength(2));
    expect(((grant(authId)['executions'] as List).last as Map)['id'], successors(first).single.id);
  });

  test('missing, stale or mismatched protected authorization stays blocked for the owner', () async {
    final (first, authId, _) = await protectedWorkNeedsCorrection();
    // Missing: protected work naming no authorization is not covered by a release of anything.
    await h.tool('propose_next_assignment',
        correction(first, 'Correct and migrate the schema as well. MODE=edit', operations: const ['schema_migration']));
    await rec().reconcile('demo');
    var s = await surfaces();
    expect(s['blocked_by'], isNot('authority_link_obsolete'), reason: jsonEncode(s));
    expect(s['next_actor'], 'owner');
    expect(s['handoff_eligible'], isFalse);
    expect(successors(first), isEmpty);
    // Mismatched: an authorization that does not exist.
    await h.tool('propose_next_assignment', correction(first, 'Correct the guard finding under another grant. MODE=edit',
        operations: const ['architecture_change'], authId: 'auth-demo-nonexistent'));
    await rec().reconcile('demo');
    s = await surfaces();
    expect('${s['reason']}', contains('does not exist'), reason: jsonEncode(s));
    expect(s['handoff_eligible'], isFalse);
    expect(successors(first), isEmpty);
    // Stale: the grant covers architecture_change only; a correction adding schema_migration under it stays blocked.
    await h.tool('propose_next_assignment', correction(first, 'Correct the guard finding and migrate. MODE=edit',
        operations: const ['architecture_change', 'schema_migration'], authId: authId));
    await rec().reconcile('demo');
    s = await surfaces();
    expect(s['state'], 'waiting_for_owner', reason: jsonEncode(s));
    expect(s['handoff_eligible'], isFalse);
    expect(successors(first), isEmpty);
    expect(grant(authId)['bindings'], hasLength(1));
  });

  test('concurrent publication and launch attempts start exactly one routine successor', () async {
    final (first, authId, _) = await protectedWorkNeedsCorrection();
    await h.tool('propose_next_assignment', correction(first, routine, authId: authId, excluded: true));
    final released = await h.tool('propose_next_assignment', correction(first, routine, release: authId, excluded: true));
    final id = released['proposal_id'];
    Future<Object?> attempt(Future<Object?> f) => f.then<Object?>((v) => v, onError: (Object e) => e);
    await Future.wait([
      for (var i = 0; i < 3; i++) attempt(rec().reconcile('demo', trigger: 'duplicate-$i')),
      for (var i = 0; i < 2; i++)
        attempt(h.tool('propose_next_assignment', correction(first, routine, release: authId, excluded: true))),
      for (var i = 0; i < 2; i++) attempt(h.tools.call('run_claude_task', {'project': 'demo', 'proposal_id': id})),
      attempt(rec().reconcileAll('scan')),
    ]);
    await rec().reconcile('demo');
    expect(successors(first), hasLength(1));
    await h.manager.waitFor(successors(first).single.id, const Duration(seconds: 30));
    expect(planned()['proposal_id'], id);
    expect(grant(authId)['bindings'], hasLength(1));
  });
}
