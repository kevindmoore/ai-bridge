import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Review versus continuation (Cycle 30, 2026-10-27): fetching or
/// re-delivering a completion event is never a review and never decides a
/// successor. The one continuation of an accepted execution comes from
/// get_pending_handoff, survives restarts and launches at most once.
void main() {
  late Harness h;
  setUp(() async {
    h = await Harness.create();
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
    h.autonomy.enable('demo', by: 'test');
  });
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<Execution> complete([String text = 'Routine autonomous work.']) async {
    final out = await h.call('run_claude_task', {'assignment': text});
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Future<Map<String, Object?>> event(Execution e) async =>
      h.tool('get_completion_event', {'event_id': eventIdFor(e.id)});

  Future<Map<String, Object?>> pending(String source) =>
      h.tool('get_pending_handoff', {'project': 'demo', 'source': source});

  Object? tokenOf(Map<String, Object?> p) =>
      (p['review_coordination'] as Map?)?['review_token'];

  Future<ToolOutput> accept(Execution e, {Object? token}) =>
      h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': ?token,
      });

  Future<String> launch(Execution after, String text) async {
    final out = await h.call('run_claude_task', {
      'assignment': text,
      'follows_execution_id': after.id,
    });
    return out.structured['execution_id'] as String;
  }

  Map<String, Map> stages(Map<String, Object?> s) => {
    for (final x in ((s['delivery'] as Map)['stages'] as List).cast<Map>())
      '${x['id']}': x,
  };

  test('1-3. duplicate fetches before and after an independent review leave '
      'the successor authorized (Cycle 30)', () async {
    final e = await complete();
    // Two ChatGPT paths fetch the event before the review (the GitHub task
    // and the MCP-event run, one second apart in Cycle 30).
    expect(((await event(e))['event'] as Map)['duplicate'], isFalse);
    final second = await event(e);
    expect((second['event'] as Map)['duplicate'], isTrue);
    expect(second['rule'], isNot(contains('If event.duplicate is true')));
    expect(second['rule'], contains('never decides'));
    final p = await pending('mcp_event');
    expect(p['action'], 'review');
    await accept(e, token: tokenOf(p));
    // After the review: a third fetch is still a duplicate, and the
    // continuation is authorized all the same.
    final third = await event(e);
    expect((third['event'] as Map)['duplicate'], isTrue);
    final next = (third['next'] as Map).cast<String, Object?>();
    expect(next['action'], 'start_next_cycle');
    expect((next['continuation'] as Map)['authorized'], isTrue);
    final after = await pending('mcp_event');
    expect(after['action'], 'start_next_cycle');
    expect(after['instructions'], contains('may launch it now'));
    expect(after['safety'], contains('needs no further confirmation'));
    final c = (after['continuation'] as Map).cast<String, Object?>();
    expect(c, containsPair('predecessor', e.id));
    expect(c, containsPair('kind', 'next'));
    expect(c['successor'], isNull);
    expect(c['blocked_because'], isNull);
    // Successor eligibility is real: it launches, and the record follows.
    final s = await launch(e, 'The authorized next cycle.');
    final done = await pending('mcp_event');
    expect((done['continuation'] as Map)['successor'], s);
    expect((done['continuation'] as Map)['authorized'], isFalse);
    await h.manager.waitFor(s, const Duration(seconds: 30));
  });

  test(
    '4-5. concurrent reviewers: a second event-triggered task never '
    'shares the claim; one valid token; stale tokens record nothing',
    () async {
      final e = await complete();
      final mcp = await pending('mcp_event');
      expect(tokenOf(mcp), isNotNull);
      // The MCP-event run is reviewing (it has read evidence): the GitHub
      // task, a separate run with the same holder, waits instead of sharing.
      await h.call('get_review_evidence', {'execution_id': e.id});
      final github = await pending('github_event');
      expect(github['action'], 'wait');
      expect(tokenOf(github), isNull);
      final history =
          (ReviewClaims(h.config.stateDir).read(e.id)['history'] as List)
              .cast<Map>();
      expect(history.last['route'], 'mcp_event');
      await accept(e, token: tokenOf(mcp));
      // A stale or foreign token is rejected and changes nothing.
      await expectLater(
        accept(e, token: 99),
        throwsA(
          isA<ToolError>().having(
            (x) => x.message,
            'message',
            contains('no longer valid'),
          ),
        ),
      );
      final s = stages(await h.monitor.summary(e));
      expect(s['claimed']!['state'], 'done');
      expect(s['claimed']!['detail'], contains('route: MCP Events'));
      expect(s['review']!['state'], 'accepted');
    },
  );

  test('4b. simultaneous event tasks before any progress: the second takes '
      'over, fenced, so exactly one token can record', () async {
    final e = await complete();
    final first = await pending('mcp_event');
    final second = await pending('github_event');
    expect(tokenOf(second), isNotNull);
    expect(tokenOf(second), isNot(tokenOf(first)));
    await expectLater(
      accept(e, token: tokenOf(first)),
      throwsA(isA<ToolError>()),
    );
    await accept(e, token: tokenOf(second));
    expect(h.store.reviewOf(e)['status'], 'reviewed');
  });

  test(
    '6. duplicate successor prevention: concurrent launches start one',
    () async {
      final e = await complete();
      await accept(e);
      final results = await Future.wait([
        for (final n in [1, 2, 3])
          launch(
            e,
            'Parallel successor attempt $n.',
          ).then<Object>((id) => id).catchError((Object err) => err),
      ]);
      final started = results.whereType<String>().toList();
      expect(started, hasLength(1));
      expect(results.whereType<ToolError>(), hasLength(2));
      await h.manager.waitFor(started.single, const Duration(seconds: 30));
    },
  );

  test('7. restart: the accepted review and the authorized continuation '
      'survive, and one successor stays one', () async {
    final e = await complete();
    final p = await pending('mcp_event');
    await accept(e, token: tokenOf(p));
    await h.restart();
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
    final after = await pending('mcp_event');
    expect(after['action'], 'start_next_cycle');
    expect((after['continuation'] as Map)['authorized'], isTrue);
    final s = await launch(e, 'Successor after a restart.');
    await h.manager.waitFor(s, const Duration(seconds: 30));
    await h.restart();
    await expectLater(
      launch(e, 'A second successor after another restart.'),
      throwsA(isA<ToolError>()),
    );
    expect(
      h.manager
          .recent('demo', limit: 50)
          .where((x) => x.followsExecutionId == e.id),
      hasLength(1),
    );
  });

  test('a repeated decision is not a second review', () async {
    final e = await complete();
    await accept(e);
    final first = h.store.reviewOf(e)['at'];
    final again = await accept(e);
    expect(again.structured['unchanged'], isTrue);
    expect(h.store.reviewOf(e)['at'], first);
    final reviews =
        (ReviewClaims(h.config.stateDir).read(e.id)['history'] as List)
            .cast<Map>()
            .where((x) => '${x['event']}'.startsWith('review recorded'));
    expect(reviews, hasLength(1));
  });

  test('11. authorization failures say exactly why nothing may start', () async {
    final e = await complete();
    expect(
      ((await pending('mcp_event'))['continuation'] as Map)['blocked_because'],
      contains('is not recorded yet'),
    );
    await accept(e);
    h.autonomy.disable('demo', by: 'test');
    final off = (await pending('mcp_event'))['continuation'] as Map;
    expect(off['authorized'], isFalse);
    expect(off['blocked_because'], contains('user authorizes'));
    await expectLater(
      launch(e, 'Not authorized without autonomy or a batch.'),
      throwsA(isA<ToolError>()),
      reason:
          'manual continuation now requires approval of its exact durable proposal',
    );
  });

  test('9, 12. an authorized but unlaunched successor and an unconfirmed '
      'report are visible, never shown as complete', () async {
    final e = await complete();
    final p = await pending('mcp_event');
    await accept(e, token: tokenOf(p));
    final summary = await h.monitor.summary(e);
    final s = stages(summary);
    expect(s['next']!['state'], 'authorized');
    expect(s['next']!['detail'], contains('not launched'));
    expect(s['report']!['state'], 'unconfirmed');
    expect(s['delivered']!['state'], 'none', reason: 'no local handoff here');
    expect((summary['delivery'] as Map)['blocker'], contains('not launched'));
  });
}
