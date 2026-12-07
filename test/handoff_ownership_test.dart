import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// Regression coverage for the missing completion handoff of
/// exec_20261024_192618_fc3623: who owns a review claim (this handoff,
/// another local process, a conversation, the scheduled task), and the
/// notification that must reach the conversation exactly once.
void main() {
  late Harness h;
  late FakeMac mac;
  late String state;
  ChatgptHandoffAgent? agent;

  setUp(() async {
    h = await Harness.create();
    state = h.config.stateDir;
    mac = FakeMac();
    ChatgptHandoffAgent.enable(
      state,
      HandoffSettings(conversationUrl: handoffUrl),
      by: 'test',
    );
  });
  tearDown(() async {
    await agent?.stop();
    agent = null;
    await h.shutdown();
    h.dispose();
  });

  Future<void> startAgent({
    Duration cloudInterval = const Duration(minutes: 60),
  }) async {
    agent = ChatgptHandoffAgent(
      state,
      settings: HandoffSettings(
        conversationUrl: handoffUrl,
        cloudCheckInterval: cloudInterval,
      ),
      channel: ChromeChat(
        helper: '/nonexistent',
        conversationUrl: handoffUrl,
        windows: mac,
        runHelper: mac.helper,
        readyTimeout: const Duration(milliseconds: 100),
        poll: const Duration(milliseconds: 10),
      ),
      retryDelays: const [Duration(milliseconds: 40)],
      sessionRecheck: const Duration(milliseconds: 100),
      log: (_) {},
    );
    await agent!.start();
  }

  Future<Map<String, Object?>> until(
    String id,
    bool Function(Map<String, Object?> r) ok,
  ) async {
    for (var i = 0; i < 150; i++) {
      final r = agent!.record(id);
      if (r != null && ok(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent!.record(id) ?? {};
  }

  bool delivered(Map<String, Object?> r) => r['state'] == 'delivered';
  bool waiting(Map<String, Object?> r) => r['state'] == 'waiting';
  bool held(Map<String, Object?> r) => r['state'] == 'held';
  ReviewClaims claims() => ReviewClaims(state);
  String claimPath(String exec) => '$state/chatgpt_handoff/claims/$exec.json';

  Future<Execution> complete([String text = 'Finished routine work.']) async {
    final e = await h.run(text);
    await h.completion(e);
    return e;
  }

  Future<Map<String, Object?>> pending(String source) =>
      h.tool('get_pending_handoff', {'source': source});
  int? token(Map<String, Object?> p) =>
      (p['review_coordination'] as Map?)?['review_token'] as int?;
  Future<void> decide(
    String id, {
    int? tok,
    String status = 'needs_correction',
    bool userDecision = false,
  }) => h.call('set_review_status', {
    'execution_id': id,
    'status': status,
    'acceptance_met': status == 'reviewed',
    if (status == 'needs_correction') 'open_issues': ['still failing'],
    'user_decision_required': ?(userDecision ? true : null),
    'review_token': ?tok,
  });

  group('the fc3623 defect', () {
    test('reproduced sequence: a failed first delivery, then an evidence '
        'fetch, no longer blocks the handoff', () async {
      mac.online = false; // Attempt 1 fails (like the tab that was closed).
      await startAgent();
      final e = await complete();
      final id = eventIdFor(e.id);
      await until(id, (r) => ((r['attempts'] as int?) ?? 0) >= 1);
      final own = claims().read(e.id);
      expect(own['generation'], 1);
      expect((own['owner'] as Map)['event_id'], id);
      // ChatGPT (any client) reads the completion event: no claim taken.
      await h.call('get_completion_event', {'event_id': id});
      expect(claims().read(e.id)['generation'], 1);
      expect(ReviewClaims.ownerOf(claims().read(e.id)), ReviewClaims.local);
      mac.online = true;
      final d = await until(id, delivered);
      expect(d['review_token'], 1);
      expect(d['error'], isNot(contains('already reviewing')));
      expect(mac.submitted, hasLength(1));
      expect(mac.submitted.single, contains('review_token=1'));
      expect(mac.submitted.single, contains('completion report'));
    });

    test(
      'the exact live claim file (local_handoff claimed by a '
      'conversation, generation 2) is a conversation\'s claim: waited on '
      'while it works, recorded review held, never a second request',
      () async {
        mac.asleep = true;
        await startAgent(cloudInterval: const Duration(milliseconds: 400));
        final e = await complete();
        final id = eventIdFor(e.id);
        await until(id, waiting);
        ChatgptHandoffAgent.writeJson(claimPath(e.id), {
          'execution_id': e.id,
          'event_id': id,
          'state': 'claimed',
          'holder': 'local_handoff',
          'generation': 2,
          'claimed_at': DateTime.now().toUtc().toIso8601String(),
          'claimed_by': 'conversation',
          'history': const [],
        });
        mac.asleep = false;
        final w = await until(id, (r) => r['claim_wait'] == ReviewClaims.chat);
        expect(w['error'], contains('a ChatGPT conversation is reviewing it'));
        // That conversation records its decision (as on 2026-10-24).
        await decide(e.id, tok: 2);
        final r = await until(id, held);
        expect(r['reason'], contains('already handled'));
        await Future<void>.delayed(const Duration(milliseconds: 600));
        expect(mac.submitted, isEmpty);
        expect(
          (h.store.read(e)!['review'] as Map)['status'],
          'needs_correction',
        );
      },
    );

    test('the same live claim, idle for a whole interval: taken over and '
        'delivered once, fenced', () async {
      await startAgent(cloudInterval: const Duration(milliseconds: 400));
      mac.asleep = true;
      final e = await complete();
      final id = eventIdFor(e.id);
      await until(id, waiting);
      ChatgptHandoffAgent.writeJson(claimPath(e.id), {
        'execution_id': e.id,
        'state': 'claimed',
        'holder': 'local_handoff',
        'generation': 2,
        'claimed_at': DateTime.now().toUtc().toIso8601String(),
        'claimed_by': 'conversation',
      });
      mac.asleep = false;
      final d = await until(id, delivered);
      expect(d['review_token'], 3);
      expect(mac.submitted, hasLength(1));
      await expectLater(decide(e.id, tok: 2), throwsA(isA<ToolError>()));
    });
  });

  test('two competing local processes: one owner; a dead owner\'s claim is '
      'continued', () {
    var alive = {111};
    final c = ReviewClaims(state, isAlive: alive.contains);
    final a = c.claim(
      'exec_x',
      ReviewClaims.local,
      observer: ReviewClaims.localAgent,
      owner: {'event_id': 'evt-exec_x', 'pid': 111},
    );
    expect(a.granted, isTrue);
    final b = c.claim(
      'exec_x',
      ReviewClaims.local,
      observer: ReviewClaims.localAgent,
      owner: {'event_id': 'evt-exec_x', 'pid': 222},
    );
    expect(b.granted, isFalse);
    expect(b.reason, contains('another local handoff process (pid 111)'));
    alive = {222};
    final c2 = ReviewClaims(state, isAlive: alive.contains);
    final again = c2.claim(
      'exec_x',
      ReviewClaims.local,
      observer: ReviewClaims.localAgent,
      owner: {'event_id': 'evt-exec_x', 'pid': 222},
    );
    expect(again.granted, isTrue);
    expect(again.token, a.token, reason: 'same claim, continued');
    expect(
      ((again.claim['history'] as List).last as Map)['event'],
      'continued by its handoff',
    );
  });

  test('local ownership is kept across failed retries; a scheduled task '
      'still takes over a delivery that keeps failing', () async {
    mac.online = false;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, (r) => ((r['attempts'] as int?) ?? 0) >= 4);
    final c = claims().read(e.id);
    expect(c['state'], 'claimed');
    expect(c['generation'], 1, reason: 'never re-claimed or released');
    expect((c['owner'] as Map)['pid'], pid);
    // Two scheduled-task checks see no review progress: takeover.
    expect((await pending('scheduled_task'))['action'], 'wait');
    final t = await pending('scheduled_task');
    expect(t['action'], 'review');
    expect(token(t), 2);
    final w = await until(id, (r) => r['claim_wait'] == ReviewClaims.cloud);
    expect(w['state'], 'waiting');
    await decide(e.id, tok: 2);
    await until(id, held);
    expect(mac.submitted, isEmpty);
  }, timeout: const Timeout.factor(3)); // Four delivery retries.

  test('restart during ownership: the new agent process continues its own '
      'claim', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, waiting);
    await agent!.stop();
    // The claim an earlier agent process (now gone) held.
    ChatgptHandoffAgent.writeJson(claimPath(e.id), {
      'execution_id': e.id,
      'event_id': id,
      'state': 'claimed',
      'holder': 'local_handoff',
      'generation': 1,
      'claimed_by': 'local_agent',
      'owner': {'event_id': id, 'pid': 999999},
      'history': const [],
    });
    mac.asleep = false;
    await startAgent();
    final d = await until(id, delivered);
    expect(d['review_token'], 1);
    expect(mac.submitted, hasLength(1));
  });

  test('review recorded before the notification: by a conversation, '
      'nothing is sent; by the scheduled task, one report (no second '
      'review request)', () async {
    mac.asleep = true;
    await startAgent();
    final a = await complete('Reviewed in a conversation first.');
    await until(eventIdFor(a.id), waiting);
    final c = await pending('conversation');
    await decide(a.id, tok: token(c), status: 'reviewed');
    await until(eventIdFor(a.id), held);

    final b = await complete('Reviewed by the scheduled task first.');
    await until(eventIdFor(b.id), waiting);
    final t = await pending('scheduled_task');
    await decide(b.id, tok: token(t));
    mac.asleep = false;
    final r = await until(eventIdFor(b.id), delivered);
    expect(r['notification'], 'report');
    expect(mac.submitted, hasLength(1));
    expect(mac.submitted.single, contains('already reviewed'));
    expect(mac.submitted.single, isNot(contains('set_review_status')));
    expect(agent!.record(eventIdFor(a.id))!['state'], 'held');
    await agent!.scan();
    expect(mac.submitted, hasLength(1));
  });

  test(
    'notification confirmed, review not yet recorded: stays delivered '
    'for days; the token stays valid; acknowledgement is not review',
    () async {
      await startAgent();
      final e = await complete();
      final id = eventIdFor(e.id);
      final d = await until(id, delivered);
      await h.call('get_completion_event', {'event_id': id});
      await agent!.scan();
      final ack = agent!.record(id)!;
      expect(ack['state'], 'acknowledged');
      expect(
        h.store.awaitingReview('demo').map((x) => x['execution_id']),
        contains(e.id),
      );
      // Days pass (simulated): nothing expires.
      final later = ReviewClaims(
        state,
        clock: () => DateTime.now().toUtc().add(const Duration(days: 4)),
      );
      expect(later.active(e.id)!['generation'], d['review_token']);
      await decide(e.id, tok: d['review_token'] as int, status: 'reviewed');
      await agent!.scan();
      expect(agent!.record(id)!['state'], 'reviewed');
      expect(mac.submitted, hasLength(1));
    },
  );

  test('completed review, no successor yet; approval required; no duplicate '
      'successor', () async {
    h.autonomy.enable('demo', by: 'test');
    await startAgent();
    Future<String> launch(String text, {String? follows}) async {
      final out = await h.call('run_claude_task', {
        'assignment': text,
        'follows_execution_id': ?follows,
      });
      final id = out.structured['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.completion(h.manager.get(id)!);
      return id;
    }

    final a = await launch('First autonomous cycle, accepted.');
    final da = await until(eventIdFor(a), delivered);
    await decide(a, tok: da['review_token'] as int, status: 'reviewed');
    await agent!.scan();
    expect(agent!.record(eventIdFor(a))!['state'], 'reviewed');
    expect((await pending('conversation'))['action'], 'start_next_cycle');
    final b = await launch('Second cycle that needs my approval.', follows: a);
    await expectLater(
      launch('A duplicate successor.', follows: a),
      throwsA(isA<ToolError>()),
    );
    final db = await until(eventIdFor(b), delivered);
    await decide(
      b,
      tok: db['review_token'] as int,
      status: 'reviewed',
      userDecision: true,
    );
    expectScopedDecision(await pending('conversation'));
    await expectLater(
      launch('Continue without approval.', follows: b),
      throwsA(isA<ToolError>()),
    );
    expect(mac.submitted, hasLength(2), reason: 'one per completion');
  });

  test(
    'long inactivity: a handoff created days ago still delivers once',
    () async {
      mac.locked = true;
      await startAgent();
      final e = await complete();
      final id = eventIdFor(e.id);
      await until(id, waiting);
      await agent!.stop();
      final p = '$state/chatgpt_handoff/handoffs/$id.json';
      final old = DateTime.now()
          .toUtc()
          .subtract(const Duration(days: 9))
          .toIso8601String();
      ChatgptHandoffAgent.writeJson(p, {
        ...ChatgptHandoffAgent.readJson(p),
        'created_at': old,
        'session_wait_since': old,
      });
      mac.locked = false;
      await startAgent();
      await until(id, delivered);
      await agent!.scan();
      expect(mac.submitted, hasLength(1));
      expect(File(p).existsSync(), isTrue);
    },
  );
}
