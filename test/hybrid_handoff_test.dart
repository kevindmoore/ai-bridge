import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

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
      h.config.stateDir,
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

  ReviewClaims claims() => ReviewClaims(state);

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
        readyTimeout: const Duration(milliseconds: 200),
        poll: const Duration(milliseconds: 10),
      ),
      retryDelays: const [Duration(milliseconds: 50)],
      sessionRecheck: const Duration(milliseconds: 100),
      log: (_) {},
    );
    await agent!.start();
  }

  Future<Map<String, Object?>> until(
    String id,
    bool Function(Map<String, Object?> r) ok,
  ) async {
    for (var i = 0; i < 100; i++) {
      final r = agent!.record(id);
      if (r != null && ok(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent!.record(id) ?? {};
  }

  bool waiting(Map<String, Object?> r) => r['state'] == 'waiting';
  bool delivered(Map<String, Object?> r) => r['state'] == 'delivered';

  Future<Execution> complete([String text = 'Finished routine work.']) async {
    final e = await h.run(text);
    await h.completion(e);
    return e;
  }

  Future<Map<String, Object?>> cloud() =>
      h.tool('get_pending_handoff', {'source': 'scheduled_task'});
  Future<Map<String, Object?>> conversation() =>
      h.tool('get_pending_handoff', {'source': 'conversation'});

  /// Records a decision; [token] is a get_pending_handoff coordination
  /// (or any map) carrying `review_token`.
  Future<void> review(String id, {String status = 'reviewed', Object? token}) =>
      h.call('set_review_status', {
        'execution_id': id,
        'status': status,
        'acceptance_met': status == 'reviewed',
        if (status == 'needs_correction') 'open_issues': ['a_test.dart fails'],
        if (token is Map && token['review_token'] != null)
          'review_token': token['review_token'],
      });

  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 400));

  test('1. immediate handoff: delivered once and claimed for the local '
      'path; the scheduled task waits', () async {
    await startAgent();
    final e = await complete();
    final r = await until(eventIdFor(e.id), delivered);
    expect(r['attempts'], 1);
    expect(mac.submitted, hasLength(1));
    expect(claims().active(e.id)!['holder'], ReviewClaims.local);
    final c = await cloud();
    expect(c['action'], 'wait');
    expect(c['instructions'], contains('local Chrome handoff delivered'));
    expect(
      (await conversation())['action'],
      'review',
      reason: 'the conversation that received it reviews it',
    );
  });

  test('2. screen saver: waits without attempts and is discoverable as '
      'awaiting cloud review', () async {
    mac.saver = true;
    await startAgent();
    final e = await complete();
    final r = await until(eventIdFor(e.id), waiting);
    expect(r['error'], contains('screen saver'));
    expect(r['attempts'] ?? 0, 0);
    expect(r['awaiting_cloud_review'], isTrue);
    final c = await cloud();
    expect(c['action'], 'review');
    final coord = c['review_coordination'] as Map;
    expect((coord['local_delivery'] as Map)['state'], 'waiting');
    expect((coord['claim'] as Map)['holder'], ReviewClaims.cloud);
    expect(mac.submitted, isEmpty);
  });

  test('3. displays asleep: informational heartbeat; delivered once when '
      'the user is back and nothing claimed it', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final beat = ChatgptHandoffAgent.readJson(
      '$state/chatgpt_handoff/agent.json',
    );
    expect((beat['local'] as Map)['kind'], 'displays_asleep');
    expect((beat['local'] as Map)['available'], isFalse);
    mac.asleep = false;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['attempts'], 1);
    expect(mac.submitted, hasLength(1));
  });

  test('4. locked session: never failed while waiting; the cloud path can '
      'review it meanwhile; one report when the Mac is back', () async {
    mac.locked = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    await settle(); // Several rechecks.
    expect(agent!.record(eventIdFor(e.id))!['state'], 'waiting');
    final claimed1 = await cloud();
    expect(claimed1['action'], 'review');
    await review(e.id, token: claimed1['review_coordination']);
    await settle();
    expect(agent!.record(eventIdFor(e.id))!['state'], 'waiting');
    expect(mac.submitted, isEmpty, reason: 'nothing while locked');
    mac.locked = false;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['notification'], 'report');
    expect(mac.submitted, hasLength(1));
  });

  test('5. Chrome unavailable: waits (no attempt, never failed), then '
      'delivered once Chrome runs', () async {
    mac.chrome = false;
    await startAgent();
    final e = await complete();
    final w = await until(eventIdFor(e.id), waiting);
    expect(w['error'], contains('Chrome is not running'));
    expect(w['attempts'] ?? 0, 0);
    await settle();
    expect(agent!.record(eventIdFor(e.id))!['state'], 'waiting');
    final beat = ChatgptHandoffAgent.readJson(
      '$state/chatgpt_handoff/agent.json',
    );
    expect((beat['local'] as Map)['kind'], 'chrome');
    expect(
      ReviewClaims.ownerOf(claims().read(e.id)),
      ReviewClaims.local,
      reason: 'its claim is kept across the failed attempt',
    );
    mac.chrome = true;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['attempts'], 1);
    expect(mac.submitted, hasLength(1));
  });

  test('6. cloud review before the user returns: one report when they are '
      'back, never a second review request', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final claimed2 = await cloud();
    expect(claimed2['action'], 'review');
    await review(e.id, token: claimed2['review_coordination']);
    expect(
      (claims().read(e.id)['reviewed'] as Map)['holder'],
      ReviewClaims.cloud,
    );
    mac.asleep = false;
    final r = await until(eventIdFor(e.id), delivered);
    expect(r['notification'], 'report');
    await settle();
    await agent!.scan();
    expect(mac.submitted, hasLength(1));
    expect(mac.submitted.single, contains('already reviewed'));
    expect((await cloud())['action'], isNot('review'));
  });

  test('7. the user returns before the hourly check: local delivery, and '
      'the later cloud check does not review again', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    mac.asleep = false;
    await until(eventIdFor(e.id), delivered);
    final c = await cloud();
    expect(c['action'], 'wait');
    await review(e.id); // The conversation records its review.
    expect(claims().active(e.id), isNull);
    expect((await cloud())['action'], isNot('review'));
    expect(mac.submitted, hasLength(1));
  });

  test('8. overlapping local and cloud: one holder at a time, never two '
      'reviews', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    expect((await cloud())['action'], 'review');
    mac.asleep = false; // Back while the scheduled task reviews.
    final w = await until(
      eventIdFor(e.id),
      (r) => r['claim_wait'] == ReviewClaims.cloud,
    );
    expect(w['state'], 'waiting');
    expect(w['error'], contains('scheduled task is reviewing'));
    final conv = await conversation();
    expect(conv['action'], 'wait', reason: 'no competing review');
    expect(mac.submitted, isEmpty);

    // Simultaneous claims from separate processes: exactly one holder and
    // one generation.
    final go = File('$state/go');
    final racers = [
      for (var i = 0; i < 8; i++)
        Process.run(Platform.resolvedExecutable, [
          'test/tool/claim_race.dart',
          state,
          i.isEven ? ReviewClaims.local : ReviewClaims.cloud,
          go.path,
        ]),
    ];
    await Future<void>.delayed(const Duration(seconds: 3));
    go.writeAsStringSync('go');
    final out = [
      for (final r in await Future.wait(racers)) '${r.stdout}'.trim(),
    ];
    // Every grant got its own generation (no lost update, no two owners of
    // one generation); later grants are renewals or fenced takeovers.
    final granted = out.where((l) => l.startsWith('true')).toList();
    final byGeneration = <String, Set<String>>{};
    for (final l in granted) {
      final [_, holder, gen] = l.split(' ');
      byGeneration.putIfAbsent(gen, () => {}).add(holder);
    }
    expect(
      byGeneration.values.every((h) => h.length == 1),
      isTrue,
      reason: '$out',
    );
    final last = claims().read('exec_race');
    expect(
      '${last['generation']}',
      byGeneration.keys.reduce((a, b) => int.parse(a) > int.parse(b) ? a : b),
      reason: '$out',
    );
    expect(
      (last['history'] as List).length,
      byGeneration.length,
      reason: 'one history entry per generation: $out',
    );
  }, timeout: const Timeout(Duration(minutes: 2)));

  test('9. restart while awaiting the cloud review: the claim survives, '
      'nothing is duplicated', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final first = await cloud();
    expect(first['action'], 'review');
    await agent!.stop();
    await h.restart();
    mac.asleep = false;
    await startAgent();
    await until(eventIdFor(e.id), (r) => r['claim_wait'] == ReviewClaims.cloud);
    final again = await cloud();
    expect(again['action'], 'review', reason: 'the same holder renews');
    expect(
      ((again['review_coordination'] as Map)['claim'] as Map)['claimed_at'],
      ((first['review_coordination'] as Map)['claim'] as Map)['claimed_at'],
    );
    await review(e.id);
    await until(eventIdFor(e.id), (r) => r['state'] == 'held');
    expect(mac.submitted, isEmpty);
  });

  test('10. network outage: a failed delivery never loses the completion; '
      'it stays awaiting review for either path', () async {
    mac.online = false;
    await startAgent();
    final e = await complete();
    final f = await until(
      eventIdFor(e.id),
      (r) => ((r['attempts'] as int?) ?? 0) >= 4,
    );
    expect(f['state'], 'waiting', reason: 'never failed for good');
    expect(f['submitted'], isNot(true));
    expect(
      ReviewClaims.ownerOf(claims().read(e.id)),
      ReviewClaims.local,
      reason: 'kept across retries',
    );
    expect(
      h.store.awaitingReview('demo').map((x) => x['execution_id']),
      contains(e.id),
    );
    // Two hourly checks see no review progress: the task takes over.
    expect((await cloud())['action'], 'wait');
    final c = await cloud();
    expect(c['action'], 'review');
    await review(e.id, token: c['review_coordination']);
    mac.online = true;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['notification'], 'report');
    await settle();
    expect(mac.submitted, hasLength(1));
  });

  test('11. cloud task unavailable: its claim never expires; after a full '
      'check interval without progress the local handoff takes over, '
      'fenced', () async {
    mac.asleep = true;
    await startAgent(cloudInterval: const Duration(milliseconds: 600));
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final c = await cloud();
    expect(c['action'], 'review');
    final token = (c['review_coordination'] as Map)['review_token'];
    // The run disappears (paused for an approval, or the task deleted).
    mac.asleep = false;
    final w = await until(
      eventIdFor(e.id),
      (r) => r['claim_wait'] == ReviewClaims.cloud,
    );
    expect(w['state'], 'waiting', reason: 'no takeover within the interval');
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['review_token'], (token as int) + 1);
    expect(mac.submitted, hasLength(1));
    expect(mac.submitted.single, contains('review_token=${token + 1}'));
    // The interrupted run resumes and tries to record: fenced out.
    await expectLater(
      review(e.id, token: {'review_token': token}),
      throwsA(isA<ToolError>()),
    );
    expect(
      h.store.read(e)!['review'],
      anyOf(isNull, containsPair('status', 'not_reviewed')),
    );
  });

  test('12. reviewed but no successor yet: the next check continues exactly '
      'once (follows_execution_id)', () async {
    h.autonomy.enable('demo', by: 'test');
    mac.asleep = true;
    await startAgent();
    final out = await h.call('run_claude_task', {
      'assignment': 'Autonomous routine cycle while the Mac is away.',
    });
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    await h.completion(h.manager.get(id)!);
    await until(eventIdFor(id), waiting);
    final claimed3 = await cloud();
    expect(claimed3['action'], 'review');
    await review(id, token: claimed3['review_coordination']);
    // The run ended before launching; the next check offers the cycle.
    final next = await cloud();
    expect(next['action'], 'start_next_cycle');
    expect(next['instructions'], contains('follows_execution_id="$id"'));
    expect((await conversation())['action'], 'start_next_cycle');
    final b = await h.call('run_claude_task', {
      'assignment': 'The next routine cycle.',
      'follows_execution_id': id,
    });
    await expectLater(
      h.call('run_claude_task', {
        'assignment': 'The same cycle from the other path.',
        'follows_execution_id': id,
      }),
      throwsA(isA<ToolError>()),
    );
    expect(
      h.manager.recent('demo').where((x) => x.followsExecutionId == id),
      hasLength(1),
    );
    await h.manager.waitFor(
      b.structured['execution_id'] as String,
      const Duration(seconds: 30),
    );
  });

  test('13. denied protected operation: the cloud path gets the same '
      'exclusion rule and cannot continue without it', () async {
    h.autonomy.enable('demo', by: 'test');
    mac.locked = true;
    await startAgent();
    final out = await h.call('run_claude_task', {
      'assignment':
          'Feature work whose tests fail and that tries a push. '
          '${bashRun(h.tp.root.path, 'push', [failingTest, deniedPush])}',
    });
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    expect(h.store.read(e)!['denials_needing_user'], 1);
    await until(eventIdFor(id), waiting);
    final claimed4 = await cloud();
    expect(claimed4['action'], 'review');
    await review(
      id,
      status: 'needs_correction',
      token: claimed4['review_coordination'],
    );
    final next = await cloud();
    expect(next['action'], 'start_correction_cycle');
    expect(next['instructions'], contains('protected_operations_excluded'));
    expect(next['instructions'], contains('git push origin main'));
    await expectLater(
      h.call('run_claude_task', {
        'assignment': 'Correction that ignores the denial.',
        'follows_execution_id': id,
        'continuation_kind': 'correction',
        'correction_reason': 'Fix the failing test.',
        'tests_to_rerun': 'flutter test test/a_test.dart',
      }),
      throwsA(isA<ToolError>()),
    );
    expect(
      scheduledTaskInstruction('demo'),
      contains('never retry or work around an operation the bridge denied'),
    );
  });

  test('14. duplicate completion events: one handoff, one claim, no second '
      'delivery', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final ev = ChatgptHandoffAgent.readJson(
      '$state/completion_events/${eventIdFor(e.id)}.json',
    );
    ChatgptHandoffAgent.writeJson('$state/completion_events/evt-dup.json', {
      ...ev,
      'event_id': 'evt-dup',
    });
    await agent!.scan();
    expect(agent!.record('evt-dup'), isNull);
    final a = await cloud();
    final b = await cloud();
    expect(a['action'], 'review');
    expect(b['action'], 'review', reason: 'the same run checking twice');
    mac.asleep = false;
    await settle();
    expect(mac.submitted, isEmpty, reason: 'the cloud holds the review');
    await review(e.id);
    await until(eventIdFor(e.id), (r) => r['state'] == 'held');
    await agent!.scan();
    expect(mac.submitted, isEmpty);
    expect(
      agent!.records().where((r) => r['execution_id'] == e.id),
      hasLength(1),
    );
  });

  test('15. history is preserved: claims, takeover, handoff record and '
      'reviews', () async {
    mac.asleep = true;
    await startAgent(cloudInterval: const Duration(milliseconds: 400));
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    await cloud();
    mac.asleep = false;
    final d = await until(eventIdFor(e.id), delivered); // Local takes over.
    await review(
      e.id,
      status: 'needs_correction',
      token: {'review_token': d['review_token']},
    );
    await review(e.id); // A later manual decision.
    final c = claims().read(e.id);
    final events = [
      for (final x in (c['history'] as List).cast<Map>())
        '${x['event']} ${x['holder']} ${x['generation']}',
    ];
    expect(events, [
      'claimed scheduled_task 1',
      'taken over local_handoff 2',
      'review recorded: needs_correction local_handoff 2',
      'review recorded: reviewed untokened decision 3',
    ]);
    final rec = agent!.record(eventIdFor(e.id))!;
    expect(rec['submitted'], isTrue);
    expect(rec['session_wait_since'], isNull);
    expect(rec['created_at'], isNotNull);
    final completion = h.store.read(e)!;
    expect((completion['review'] as Map)['status'], 'reviewed');
    expect(completion['review_history'], isNotEmpty);
  });

  group('live regression: "a conversation is reviewing it" (2026-10-24)', () {
    test('reading the completion event never takes the review', () async {
      final e = await complete();
      await h.call('get_completion_event', {'event_id': eventIdFor(e.id)});
      expect(claims().active(e.id), isNull);
      expect((await cloud())['action'], 'review', reason: 'still free');
    });

    test(
      'the agent continues its own claim instead of blocking itself',
      () async {
        final e = await complete();
        // A claim the agent made before it stopped (no delivery recorded).
        final own = claims().claim(
          e.id,
          ReviewClaims.local,
          observer: ReviewClaims.localAgent,
        );
        await startAgent();
        final d = await until(eventIdFor(e.id), delivered);
        expect(d['review_token'], own.token);
        expect(mac.submitted, hasLength(1));
      },
    );

    test('an idle conversation claim is taken over after one interval; an '
        'active one is not', () async {
      mac.asleep = true;
      await startAgent(cloudInterval: const Duration(milliseconds: 500));
      final e = await complete();
      await until(eventIdFor(e.id), waiting);
      final conv = await conversation(); // e.g. a Codex/Work review
      expect(conv['action'], 'review');
      mac.asleep = false;
      await until(
        eventIdFor(e.id),
        (r) => r['claim_wait'] == ReviewClaims.chat,
      );
      // The conversation keeps working: fetching evidence is progress.
      for (var i = 0; i < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        await h.call('get_review_evidence', {'execution_id': e.id});
      }
      expect(mac.submitted, isEmpty, reason: 'no takeover while it works');
      // Then it goes quiet for a whole interval: the agent takes over.
      final d = await until(eventIdFor(e.id), delivered);
      expect(
        d['review_token'],
        ((conv['review_coordination'] as Map)['review_token'] as int) + 1,
      );
      expect(mac.submitted, hasLength(1));
    });

    test('full chain: notification, evidence, fenced review, successor '
        'eligibility', () async {
      h.autonomy.enable('demo', by: 'test');
      await startAgent();
      final out = await h.call('run_claude_task', {
        'assignment': 'One autonomous cycle reviewed through the handoff.',
      });
      final id = out.structured['execution_id'] as String;
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.completion(h.manager.get(id)!);
      final d = await until(eventIdFor(id), delivered);
      final token = d['review_token'] as int;
      expect(mac.submitted.single, contains('review_token=$token'));
      // ChatGPT answers the message in the conversation.
      await h.call('get_completion_event', {'event_id': eventIdFor(id)});
      final c = await conversation();
      expect(c['action'], 'review', reason: 'answering its own delivery');
      expect((c['review_coordination'] as Map)['review_token'], token);
      for (final t in [
        'get_review_evidence',
        'get_error_report',
        'get_test_evidence',
        'get_code_changes',
      ]) {
        await h.call(t, {'execution_id': id});
      }
      await h.call('set_review_status', {
        'execution_id': id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': token,
      });
      await agent!.scan();
      expect(agent!.record(eventIdFor(id))!['state'], 'reviewed');
      expect((await conversation())['action'], 'start_next_cycle');
      expect(mac.submitted, hasLength(1));
    });
  });

  group('cloud fallback status and instruction', () {
    test('not configured, configured (unverified), available, stale', () {
      String status({bool declared = false, DateTime? now}) =>
          '${cloudFallbackStatus(state, declared: declared, now: now)['status']}';
      expect(status(), 'not_configured');
      expect(status(declared: true), 'configured_unverified');
      File('$state/handoff.json').writeAsStringSync(
        jsonEncode({
          'polls': {
            'scheduled_task': {
              'last_at': DateTime.now().toUtc().toIso8601String(),
              'count': 1,
            },
          },
        }),
      );
      expect(status(), 'available');
      expect(
        status(now: DateTime.now().toUtc().add(const Duration(hours: 3))),
        'unavailable',
      );
      // A Work task following the event instructions checks as mcp_event:
      // the newer check counts, and both sources add up.
      File('$state/handoff.json').writeAsStringSync(
        jsonEncode({
          'polls': {
            'scheduled_task': {'last_at': '2026-01-01T00:00:00Z', 'count': 2},
            'mcp_event': {
              'last_at': DateTime.now().toUtc().toIso8601String(),
              'count': 3,
            },
          },
        }),
      );
      final s = cloudFallbackStatus(state, declared: false);
      expect([s['status'], s['checks']], ['available', 5]);
    });

    test('the paste-ready instruction covers the required behaviour', () {
      final t = scheduledTaskInstruction('acme-legacy');
      for (final s in [
        'get_pending_handoff with project "acme-legacy" and source '
            '"scheduled_task"',
        'post nothing',
        'get_completion_event',
        'permission denials',
        'set_review_status',
        'follows_execution_id',
        'complete, untruncated next assignment',
        'objective and measurable acceptance criteria',
        'missing source evidence',
        'domain rules or source interpretation',
        'architecture decision',
        'protected operation',
      ]) {
        expect(t, contains(s));
      }
      expect(t, isNot(contains('password')));
    });
  });
}
