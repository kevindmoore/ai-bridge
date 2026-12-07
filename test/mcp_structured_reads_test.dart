import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/continuation.dart' show compactAuthorizations;
import 'package:test/test.dart';

import 'support_review.dart';

/// MCP connectors read `structuredContent`, not the text block. These read tools used to put their whole answer in the text
/// and only a few routing keys in `structuredContent`, so a connector saw `{"project":…,"waiting":2}`. Every assertion here
/// is on `ToolOutput.structured`, the exact object a connector receives.
void main() {
  late Harness h;
  const chat = {'authenticated': true, 'principal': 'chat-owner', 'oauth_client': 'test'};
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<void> enqueue(String title, String id) => h.tools.call('enqueue_request', {
    'project': 'demo',
    'title': title,
    'text': 'Do exactly this work: $title, keeping every detail of the request.',
    'request_id': id,
    'user_request': 'Please queue this exact request for me.',
  }, caller: chat);

  Future<Execution> finished() async {
    final out = await h.call('run_claude_task', {'assignment': 'First cycle of demo work. MODE=edit please.'});
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  /// The fixture: two waiting requests and a finished, unreviewed execution.
  Future<Execution> fixture() async {
    await enqueue('First request', 'chat-op-0001');
    await enqueue('Second request', 'chat-op-0002');
    return finished();
  }

  test('list_queued_requests: queue_id and version of every waiting request, in order', () async {
    await fixture();
    final s = (await h.call('list_queued_requests', {'project': 'demo'})).structured;
    expect(s['waiting_count'], 2);
    final rows = (s['waiting'] as List).cast<Map>();
    expect([for (final r in rows) r['title']], ['First request', 'Second request']);
    for (final r in rows) {
      expect(r['queue_id'], isA<String>());
      expect(r['version'], isA<String>());
    }
    expect(s.containsKey('next_for_reviewer'), isTrue);
  });

  test('get_automation_status: next_for_reviewer, queue and planned assignment are present', () async {
    await fixture();
    final s = (await h.call('get_automation_status', {'project': 'demo'})).structured;
    final queue = s['request_queue'] as Map;
    final next = queue['next_for_reviewer'] as Map;
    expect(next['queue_id'], isA<String>());
    expect(next.containsKey('eligible'), isTrue);
    expect(next['title'], 'First request');
    expect(s.containsKey('planned_assignment'), isTrue);
    expect(s.containsKey('active_execution'), isTrue);
    expect(s['launch_blocker'], isA<Map>());
    expect((s['launch_blocker'] as Map).containsKey('code'), isTrue);
  });

  test('get_project_summary: the promised sections, not only a headline', () async {
    await fixture();
    h.tools.review!.summaries = ProjectSummaries(h.manager, automation: h.automation, recordOf: h.store.read);
    final s = (await h.call('get_project_summary', {'project': 'demo'})).structured;
    expect(s['headline'], isA<String>());
    for (final k in ['owner_report', 'continuation']) {
      expect(s.containsKey(k), isTrue, reason: 'missing $k in ${s.keys}');
    }
    expect(s.keys.length, greaterThan(5));
  });

  test('execution evidence tools: the verified facts, not just id/project/state', () async {
    final e = await fixture();
    Future<Map<String, Object?>> read(String n) async => (await h.call(n, {'execution_id': e.id})).structured;
    final summary = await read('get_execution_summary');
    expect(summary, containsPair('execution_id', e.id));
    expect(summary.keys, containsAll(['bridge_verified', 'claude_claims', 'completion', 'review']));
    final evidence = await read('get_review_evidence');
    expect(evidence.keys, containsAll(['1_what_changed', '4_tests_that_ran', '7_not_tested', '9_status_md']));
    final tests = await read('get_test_evidence');
    expect(tests.keys, containsAll(['counts', 'runs', 'not_run', 'outstanding_failures']));
  });

  test('get_pending_handoff: a due review returns its review_token (or an explicit reason)', () async {
    final e = await fixture();
    final s = (await h.call('get_pending_handoff', {'project': 'demo', 'source': 'mcp_event'})).structured;
    expect(s['action'], 'review');
    expect(s['instructions'], contains('set_review_status'));
    expect(s['review_token'], isNotNull, reason: 'claiming source mcp_event must issue the token');
    // The token works.
    final r = await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'review_token': s['review_token'],
    });
    expect(r.structured['status'], 'reviewed');
  });

  test('get_pending_handoff without a claim still names why no token exists', () async {
    await fixture();
    final s = (await h.call('get_pending_handoff', {'project': 'demo', 'source': 'github_event'})).structured;
    expect(s.containsKey('review_token'), isTrue);
    if (s['review_token'] == null) expect(s['review_token_reason'], isA<String>());
  });

  test('propose_next_assignment: a blocked proposal reports code, reason and who acts next', () async {
    final e = await fixture();
    await h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed', 'acceptance_met': true});
    final s = (await h.call('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'assignment': 'Second cycle continuing the first one.',
      'objective': 'Continue',
      'acceptance_criteria': 'Tests stay green.',
    })).structured;
    expect(s['launch_eligible'], isFalse);
    final blocker = s['launch_blocker'] as Map;
    expect(blocker['blocked'], isTrue);
    expect(blocker['code'], isA<String>());
    expect(blocker['reason'], isA<String>());
    expect(blocker['next_actor'], isA<String>());
    expect(s['continuation'], isA<Map>());
  });

  test('the authorization list in responses is compact, newest first, and says what it omits', () {
    final all = [
      for (var i = 0; i < 55; i++)
        <String, Object?>{
          'id': 'auth-$i',
          'operations': ['source_facts'],
          'scope': 'S' * 2000,
          'plan_sha256': 'x$i',
          'granted_at': '2026-11-${(i % 28 + 1).toString().padLeft(2, '0')}T00:00:00Z',
          'origin': {'channel': 'monitor'},
        },
    ];
    final c = compactAuthorizations(all);
    final shown = (c['owner_authorizations'] as List).cast<Map>();
    expect(shown, hasLength(8));
    expect(c['owner_authorizations_total'], 55);
    expect(c['owner_authorizations_omitted'], 47);
    expect(shown.first['scope_chars'], 2000);
    expect((shown.first['scope'] as String).length, lessThan(200));
    expect(shown.first['granted_at'].compareTo(shown.last['granted_at']), greaterThanOrEqualTo(0));
    expect(compactAuthorizations(const [])['owner_authorizations_omitted'], 0);
  });
}
