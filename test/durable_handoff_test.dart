import 'dart:convert';
import 'dart:io';

import 'dart:async';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// No arbitrary expiry or retry limit: pending handoffs and reviews survive
/// days, outages and restarts, and recovery never duplicates or overwrites.
/// Time is simulated (back-dated records, an injected claim clock) instead
/// of waited through.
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
      retryDelays: const [
        Duration(milliseconds: 20),
        Duration(milliseconds: 40),
      ],
      sessionRecheck: const Duration(milliseconds: 100),
      log: (_) {},
    );
    await agent!.start();
  }

  Future<Map<String, Object?>> until(
    String id,
    bool Function(Map<String, Object?> r) ok, {
    int tries = 150,
  }) async {
    for (var i = 0; i < tries; i++) {
      final r = agent!.record(id);
      if (r != null && ok(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent!.record(id) ?? {};
  }

  bool waiting(Map<String, Object?> r) => r['state'] == 'waiting';
  bool delivered(Map<String, Object?> r) => r['state'] == 'delivered';
  bool held(Map<String, Object?> r) => r['state'] == 'held';

  Future<Execution> complete([String text = 'Finished routine work.']) async {
    final e = await h.run(text);
    await h.completion(e);
    return e;
  }

  Future<Map<String, Object?>> cloud() =>
      h.tool('get_pending_handoff', {'source': 'scheduled_task'});
  int? tokenOf(Map<String, Object?> pending) =>
      (pending['review_coordination'] as Map?)?['review_token'] as int?;
  Future<void> decide(String id, {int? token, String status = 'reviewed'}) =>
      h.call('set_review_status', {
        'execution_id': id,
        'status': status,
        'acceptance_met': status == 'reviewed',
        'review_token': ?token,
      });
  Matcher rejected(String why) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(why)),
  );
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 400));
  String recordPath(String id) => '$state/chatgpt_handoff/handoffs/$id.json';

  test('1. a handoff pending for several days is still pending, and is '
      'delivered once when the Mac is available', () async {
    mac.locked = true;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, waiting);
    await agent!.stop();
    // Five days pass (simulated: the record is back-dated).
    final old = DateTime.now()
        .toUtc()
        .subtract(const Duration(days: 5))
        .toIso8601String();
    ChatgptHandoffAgent.writeJson(recordPath(id), {
      ...ChatgptHandoffAgent.readJson(recordPath(id)),
      'created_at': old,
      'session_wait_since': old,
    });
    await startAgent();
    await settle();
    final r = agent!.record(id)!;
    expect(r['state'], 'waiting', reason: 'never held or failed by age');
    expect(r['awaiting_cloud_review'], isTrue);
    expect(r['attempts'] ?? 0, 0);
    expect(
      h.store.awaitingReview('demo').map((x) => x['execution_id']),
      contains(e.id),
    );
    mac.locked = false;
    await until(id, delivered);
    expect(mac.submitted, hasLength(1));
  });

  test('2. many failed Chrome attempts, then recovery: never given up, '
      'delivered exactly once', () async {
    mac.online = false; // ChatGPT never becomes ready.
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    final w = await until(id, (r) => ((r['attempts'] as int?) ?? 0) >= 8);
    expect(w['state'], 'waiting');
    expect(w['next_attempt_at'], isNotNull);
    expect(mac.submitted, isEmpty);
    mac.online = true;
    final d = await until(id, delivered);
    expect(d['attempts'], greaterThan(8));
    await settle();
    expect(mac.submitted, hasLength(1));
  });

  test('3. a cloud review stays claimed and discoverable through days of '
      'missed hourly checks', () async {
    final e = await complete();
    final first = await cloud();
    expect(first['action'], 'review');
    // Days without any check (simulated clock): nothing expires.
    final later = ReviewClaims(
      state,
      clock: () => DateTime.now().toUtc().add(const Duration(days: 3)),
    );
    expect(later.active(e.id)!['holder'], ReviewClaims.cloud);
    expect(
      cloudFallbackStatus(
        state,
        declared: true,
        now: DateTime.now().toUtc().add(const Duration(days: 3)),
      )['status'],
      'unavailable',
      reason: 'shown as not checking; nothing blocked or discarded',
    );
    // The task comes back: same review, same token, still pending.
    final back = await cloud();
    expect(back['action'], 'review');
    expect(tokenOf(back), tokenOf(first));
    await decide(e.id, token: tokenOf(back));
    expect((h.store.read(e)!['review'] as Map)['status'], 'reviewed');
  });

  test('4. an interrupted cloud reviewer: the next run continues; the '
      'interrupted run can never record afterwards', () async {
    final e = await complete();
    final runA = await cloud();
    await h.call('get_completion_event', {'event_id': eventIdFor(e.id)});
    // Run A disappears mid-review. Run B (next hour) continues it.
    final runB = await cloud();
    expect(runB['action'], 'review');
    expect(tokenOf(runB), tokenOf(runA), reason: 'same path continues');
    await decide(e.id, token: tokenOf(runB), status: 'needs_correction');
    // Run A wakes up and tries to record its own decision.
    await expectLater(
      decide(e.id, token: tokenOf(runA)),
      rejected('no longer valid'),
    );
    expect((h.store.read(e)!['review'] as Map)['status'], 'needs_correction');
  });

  test('5. bridge server restart: the claim and the pending review '
      'survive', () async {
    final e = await complete();
    final before = await cloud();
    await h.restart();
    final after = await cloud();
    expect(after['action'], 'review');
    expect(tokenOf(after), tokenOf(before));
    await decide(e.id, token: tokenOf(after));
    expect((h.store.read(e)!['review'] as Map)['status'], 'reviewed');
  });

  test('6. handoff agent restart: a waiting handoff resumes; nothing is '
      'duplicated', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, waiting);
    await agent!.stop();
    await startAgent();
    await until(id, waiting);
    mac.asleep = false;
    await until(id, delivered);
    await agent!.stop();
    await startAgent();
    await settle();
    expect(agent!.record(id)!['state'], 'delivered');
    expect(mac.submitted, hasLength(1));
  });

  test('7. network outage across an agent restart: kept, retried, '
      'delivered once (relay: see relay_test, unlimited reconnects)', () async {
    mac.online = false;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, (r) => ((r['attempts'] as int?) ?? 0) >= 3);
    await agent!.stop();
    await startAgent();
    await until(id, (r) => ((r['attempts'] as int?) ?? 0) >= 5);
    expect(agent!.record(id)!['state'], 'waiting');
    mac.online = true;
    await until(id, delivered);
    await settle();
    expect(mac.submitted, hasLength(1));
  });

  test('8. screen saver, then display sleep: no attempts counted; delivered '
      'once when back', () async {
    mac.saver = true;
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    expect((await until(id, waiting))['error'], contains('screen saver'));
    mac
      ..saver = false
      ..asleep = true;
    await until(id, (r) => '${r['error']}'.contains('displays are asleep'));
    expect(agent!.record(id)!['attempts'] ?? 0, 0);
    mac.asleep = false;
    final d = await until(id, delivered);
    expect(d['attempts'], 1);
    expect(mac.submitted, hasLength(1));
  });

  test('9. duplicate completion events: one handoff, one message', () async {
    await startAgent();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, delivered);
    final ev = ChatgptHandoffAgent.readJson(
      '$state/completion_events/$id.json',
    );
    for (final dup in ['evt-dup-a', 'evt-dup-b']) {
      ChatgptHandoffAgent.writeJson('$state/completion_events/$dup.json', {
        ...ev,
        'event_id': dup,
      });
    }
    await agent!.scan();
    await settle();
    expect(
      agent!.records().where((r) => r['execution_id'] == e.id),
      hasLength(1),
    );
    expect(mac.submitted, hasLength(1));
  });

  test('10. concurrent review decisions with the same claim: exactly one is '
      'recorded', () async {
    final e = await complete();
    final t = tokenOf(await cloud());
    final results = await Future.wait([
      for (final status in ['reviewed', 'needs_correction'])
        decide(
          e.id,
          token: t,
          status: status,
        ).then((_) => 'ok', onError: (Object err) => '$err'),
    ]);
    expect(results.where((r) => r == 'ok'), hasLength(1), reason: '$results');
    expect(
      h.store.read(e)!['review_history'] ?? const [],
      hasLength(lessThanOrEqualTo(1)),
    );
  });

  test('11. stale ownership cannot modify a completed review', () async {
    final e = await complete();
    final cloudToken = tokenOf(await cloud());
    // The conversation reviews it manually (no token): that fences the
    // scheduled task's claim out.
    await decide(e.id);
    final after = h.store.read(e)!['review'];
    await expectLater(
      decide(e.id, token: cloudToken, status: 'needs_correction'),
      rejected('no longer valid'),
    );
    expect(h.store.read(e)!['review'], after);
    final c = ReviewClaims(state).read(e.id);
    expect(c['state'], 'reviewed');
    expect(c['generation'], (cloudToken ?? 0) + 1);
  });

  test('12. an uncertain submission is never resent; only the user\'s '
      'answer resolves it', () async {
    await startAgent();
    await agent!.stop();
    final a = await complete('Interrupted while sending (first).');
    final b = await complete('Interrupted while sending (second).');
    for (final e in [a, b]) {
      ChatgptHandoffAgent.writeJson(recordPath(eventIdFor(e.id)), {
        'event_id': eventIdFor(e.id),
        'execution_id': e.id,
        'project_id': 'demo',
        'state': 'delivering',
        'attempts': 1,
        'created_at': DateTime.now().toUtc().toIso8601String(),
      });
    }
    await startAgent();
    await settle();
    for (final e in [a, b]) {
      expect(agent!.record(eventIdFor(e.id))!['state'], 'uncertain');
    }
    await agent!.retry(eventIdFor(a.id));
    await agent!.scan();
    expect(mac.submitted, isEmpty, reason: 'never resent automatically');
    // The user checked the conversation: a was not there, b was. a is no
    // longer the project's current work (b is newer), so it is superseded
    // instead of being sent late (2026-10-30: no backlog replay).
    await agent!.reconcile(eventIdFor(a.id), false);
    await agent!.reconcile(eventIdFor(b.id), true);
    final first = agent!.record(eventIdFor(a.id))!;
    expect(first['state'], 'superseded');
    expect('${first['reason']}', contains('newer execution'));
    expect((first['reconciled'] as Map)['answer'], 'not sent');
    expect(agent!.record(eventIdFor(b.id))!['state'], 'delivered');
    expect(mac.submitted, isEmpty);
  });

  test(
    '13. user pause never blocks the review handoff; disable is final',
    () async {
      final e = await complete(); // Finished; then the user pauses.
      await h.call('pause_automation', {'project': 'demo'});
      await startAgent();
      final id = eventIdFor(e.id);
      await until(id, delivered);
      expect(mac.submitted, hasLength(1));
      await h.automation.resume('demo', by: 'test', userRequest: 'resume');

      mac.asleep = true;
      final f = await complete('Completed, then the handoff is disabled.');
      await until(eventIdFor(f.id), waiting);
      ChatgptHandoffAgent.disable(state, reason: 'user');
      mac.asleep = false;
      final d = await until(eventIdFor(f.id), held);
      expect(d['reason'], 'handoff was disabled');
      expect(d['resumable'], isNot(true));
      ChatgptHandoffAgent.enable(
        state,
        HandoffSettings(conversationUrl: handoffUrl),
        by: 'test',
      );
      await agent!.scan();
      await settle();
      expect(agent!.record(eventIdFor(f.id))!['state'], 'held');
      expect(mac.submitted, hasLength(1));
    },
  );

  test('14. no daily cycle cap (an old setting is ignored); per-task '
      'runtime and crash-loop detection stay', () async {
    h.autonomy.enable('demo', by: 'test', maxTaskMinutes: 7);
    // A file written before the owner removed the daily quotas.
    final path = '${h.config.stateDir}/autonomy/demo.json';
    final old = jsonDecode(File(path).readAsStringSync()) as Map;
    File(path).writeAsStringSync(
      jsonEncode({...old, 'max_cycles_per_day': 1, 'cooldown_minutes': 60}),
    );
    final out = await h.call('run_claude_task', {
      'assignment': 'An autonomous cycle; more may follow today.',
    });
    final id = out.structured['execution_id'] as String;
    expect(h.manager.get(id)!.deadlineMinutes, 7);
    await h.manager.waitFor(id, const Duration(seconds: 30));
    await h.completion(h.manager.get(id)!);
    final c = await cloud();
    await decide(id, token: tokenOf(c));
    final next = await cloud();
    expect(
      next['action'],
      'start_next_cycle',
      reason: '${next['instructions']}',
    );
    expect(h.autonomy.read('demo'), isNot(contains('max_cycles_per_day')));
    expect(ServiceSettings().crashLoopStarts, 5);
  });

  test(
    '15. a protected decision stops for the user; nothing continues',
    () async {
      h.autonomy.enable('demo', by: 'test');
      final out = await h.call('run_claude_task', {
        'assignment': 'Work that turns out to need a domain interpretation.',
      });
      final id = out.structured['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.completion(h.manager.get(id)!);
      final t = tokenOf(await cloud());
      await h.call('set_review_status', {
        'execution_id': id,
        'status': 'reviewed',
        'acceptance_met': true,
        'user_decision_required': true,
        'review_token': t,
      });
      final next = await cloud();
      expectScopedDecision(next);
      await expectLater(
        h.call('run_claude_task', {
          'assignment': 'Continue anyway.',
          'follows_execution_id': id,
        }),
        throwsA(isA<ToolError>()),
      );
    },
  );
}
