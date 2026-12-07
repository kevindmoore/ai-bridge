import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/delivery_status.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// Unattended completion delivery: the GitHub-triggered ChatGPT task (the
/// bridge's MCP tools called as it calls them) reviews when the local
/// Chrome handoff cannot deliver, one fenced review either way, and the
/// delivery stages say exactly what was confirmed. The Mac's session and
/// Chrome are fakes; whether ChatGPT's task really acts is not something a
/// test can show.
void main() {
  late Harness h;
  late FakeMac mac;
  late String state;
  ChatgptHandoffAgent? agent;
  final notices = <String>[];

  setUp(() async {
    h = await Harness.create();
    state = h.config.stateDir;
    mac = FakeMac();
    notices.clear();
    ChatgptHandoffAgent.enable(
      state,
      HandoffSettings(conversationUrl: handoffUrl),
      by: 'test',
    );
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
  });
  tearDown(() async {
    await agent?.stop();
    agent = null;
    await h.shutdown();
    h.dispose();
  });

  Future<void> startAgent() async {
    agent = ChatgptHandoffAgent(
      state,
      settings: HandoffSettings(conversationUrl: handoffUrl),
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
      notify: (title, message) async => notices.add('$title|$message'),
      log: (_) {},
    );
    await agent!.start();
  }

  Future<Map<String, Object?>> until(
    String id,
    bool Function(Map<String, Object?> r) ok,
  ) async {
    for (var i = 0; i < 120; i++) {
      final r = agent!.record(id);
      if (r != null && ok(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent!.record(id) ?? {};
  }

  bool waiting(Map<String, Object?> r) => r['state'] == 'waiting';
  bool delivered(Map<String, Object?> r) => r['state'] == 'delivered';
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 400));

  Future<Execution> complete([String text = 'Finished routine work.']) async {
    final e = await h.run(text);
    await h.completion(e);
    return e;
  }

  /// What the GitHub-triggered task gets from its one call.
  /// The GitHub-triggered task's calls: read the event (which never takes
  /// the review), then claim it as the event's next step says.
  Future<Map<String, Object?>> fetch(Execution e) async {
    final read =
        ((await h.tool('get_completion_event', {
                  'event_id': eventIdFor(e.id),
                }))['next']
                as Map)
            .cast<String, Object?>();
    if (read['action'] != 'review') return read;
    expect(read['instructions'], contains('source "mcp_event"'));
    expect(read['review_token'], isNull, reason: 'reading takes nothing');
    final p = await h.tool('get_pending_handoff', {'source': 'github_event'});
    return {
      'action': p['action'],
      'instructions': p['instructions'],
      'review_token': (p['review_coordination'] as Map?)?['review_token'],
    };
  }

  Future<void> review(Execution e, Object? token) =>
      h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': ?token,
      });

  Map<String, String> stages(Map<String, Object?> s) => {
    for (final x in ((s['delivery'] as Map)['stages'] as List).cast<Map>())
      '${x['id']}': '${x['state']}',
  };

  test('1. Mac locked: the GitHub-triggered task holds and records the '
      'review; one successor; the Mac gets only a report later', () async {
    mac.locked = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final next = await fetch(e);
    expect(next['action'], 'review');
    expect(next['review_token'], isNotNull);
    expect(next['instructions'], contains('unattended task'));
    expect(ReviewClaims(state).active(e.id)!['holder'], ReviewClaims.eventTask);
    // Before the review: published/fetched are not "delivered".
    var s = await h.monitor.summary(e);
    expect(stages(s)['fetched'], 'done');
    expect(stages(s)['delivered'], 'waiting');
    expect(stages(s)['review'], 'pending');
    expect(
      (s['delivery'] as Map)['blocker'],
      contains('local handoff waiting'),
    );
    await review(e, next['review_token']);
    s = await h.monitor.summary(e);
    expect(stages(s)['review'], 'accepted');
    expect(
      ((s['delivery'] as Map)['stages'] as List).cast<Map>().firstWhere(
        (x) => x['id'] == 'fetched',
      )['detail'],
      'that task recorded the review',
    );
    // An authorized successor starts once; a retry never starts a second. (Standing autonomous authority is what
    // authorizes a direct successor; manual authority would need an approved proposal.)
    h.autonomy.enable('demo', by: 'test');
    await h.call('run_claude_task', {
      'assignment': 'Next cycle. MODE=edit now.',
      'follows_execution_id': e.id,
    });
    await expectLater(
      h.call('run_claude_task', {
        'assignment': 'Next cycle again. MODE=edit now.',
        'follows_execution_id': e.id,
      }),
      throwsA(isA<ToolError>()),
    );
    await settle();
    expect(mac.submitted, isEmpty, reason: 'nothing while locked');
    mac.locked = false;
    final d = await until(eventIdFor(e.id), (r) => r['state'] != 'waiting');
    expect(d['notification'] ?? 'none', isNot('review'));
  });

  test(
    '2. Chrome closed: the waiting local claim passes to the task',
    () async {
      mac.chrome = false;
      await startAgent();
      final e = await complete();
      final w = await until(eventIdFor(e.id), waiting);
      expect(w['error'], contains('Chrome is not running'));
      expect(
        ReviewClaims.ownerOf(ReviewClaims(state).read(e.id)),
        ReviewClaims.local,
      );
      final next = await fetch(e);
      expect(next['action'], 'review');
      expect(
        ReviewClaims(state).active(e.id)!['holder'],
        ReviewClaims.eventTask,
      );
      await review(e, next['review_token']);
      expect(mac.submitted, isEmpty);
    },
  );

  test('3. a composer draft: never overwritten, you are told once, and the '
      'task can review meanwhile', () async {
    await startAgent();
    final first = await complete();
    await until(eventIdFor(first.id), delivered);
    await h.call('set_review_status', {
      'execution_id': first.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    mac.bridge!.draft = true;
    final e = await complete('Second piece of work.');
    final w = await until(
      eventIdFor(e.id),
      (r) => '${r['error']}'.contains('draft'),
    );
    expect(w['state'], 'waiting');
    await settle(); // Several retries.
    expect(
      mac.submitted,
      hasLength(1),
      reason: 'the draft was never sent over',
    );
    expect(notices, hasLength(1));
    expect(notices.single, contains('never overwritten'));
    final next = await fetch(e);
    expect(next['action'], 'review');
    await review(e, next['review_token']);
    expect(mac.submitted, hasLength(1));
  });

  test('4. a temporary failure, then delivered once; a fetch while the '
      'local path delivered waits (no second review)', () async {
    mac.online = false;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    mac.online = true;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['attempts'], greaterThan(1));
    expect(mac.submitted, hasLength(1));
    final next = await fetch(e);
    expect(next['action'], 'wait');
    expect(next['review_token'], isNull);
    final s = await h.monitor.summary(e);
    expect(stages(s)['delivered'], 'done');
  });

  test('5. a duplicate GitHub delivery claims nothing new', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final a = await fetch(e);
    // The same event delivered (and claimed) again: flagged as a duplicate,
    // and the claim stays the same generation.
    final again = await h.tool('get_completion_event', {
      'event_id': eventIdFor(e.id),
    });
    expect((again['event'] as Map)['duplicate'], isTrue);
    final b = await h.tool('get_pending_handoff', {'source': 'github_event'});
    expect(
      (b['review_coordination'] as Map)['review_token'],
      a['review_token'],
    );
    expect(ReviewClaims(state).read(e.id)['generation'], a['review_token']);
    final history = (ReviewClaims(state).read(e.id)['history'] as List)
        .cast<Map>()
        .where((x) => x['holder'] == ReviewClaims.eventTask);
    expect(history, hasLength(1), reason: 'one claim, not two');
  });

  test('6. a bridge restart during the handoff keeps one claim and one '
      'review', () async {
    mac.locked = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    await h.restart();
    h.monitor
      ..events = h.events
      ..completions = h.store
      ..automation = h.automation;
    final next = await fetch(e);
    expect(next['action'], 'review');
    await review(e, next['review_token']);
    expect(h.store.read(e)!['review'], containsPair('status', 'reviewed'));
  });

  test('7. the task claims but never reviews: the Mac takes over as soon as '
      'it is back, and the stale token is refused', () async {
    mac.asleep = true;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final next = await fetch(e);
    expect(ReviewClaims(state).active(e.id)!['holder'], ReviewClaims.eventTask);
    mac.asleep = false;
    final d = await until(eventIdFor(e.id), delivered);
    expect(d['notification'], 'review');
    expect(mac.submitted, hasLength(1));
    expect(ReviewClaims(state).active(e.id)!['holder'], ReviewClaims.local);
    await expectLater(
      review(e, next['review_token']),
      throwsA(isA<ToolError>()),
      reason: 'the task\'s review_token is stale: nothing is recorded',
    );
    expect(h.store.read(e)!['review'], containsPair('status', 'not_reviewed'));
  });

  test('MCP event handler, Mac locked and Chrome closed: it claims, '
      'reviews once, and asks for the outcome in its chat', () async {
    mac
      ..locked = true
      ..chrome = false;
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), waiting);
    final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect(p['action'], 'review');
    expect(p['instructions'], contains('execution.completed event'));
    expect(p['instructions'], contains('in this chat'));
    final token = (p['review_coordination'] as Map)['review_token'];
    expect(ReviewClaims(state).active(e.id)!['holder'], ReviewClaims.eventTask);
    // A second delivery of the same event: the same claim, no new one.
    final again = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect((again['review_coordination'] as Map)['review_token'], token);
    await review(e, token);
    final s = await h.monitor.summary(e);
    expect(stages(s)['review'], 'accepted');
    expect(mac.submitted, isEmpty);
  });

  /// The completion went to an MCP Events subscription (what the outbox
  /// records once the callback answers).
  void eventDelivered(Execution e) {
    final f = File('$state/mcp_events/deliveries/${eventIdFor(e.id)}.json')
      ..parent.createSync(recursive: true);
    f.writeAsStringSync(
      jsonEncode({
        'event_id': eventIdFor(e.id),
        'execution_id': e.id,
        'project_id': e.projectId,
        'deliveries': {
          'sub_test': {'state': 'delivered', 'attempts': 1},
        },
      }),
    );
  }

  group('2026-10-30 Cycle 66: the MCP Events task owns the review', () {
    test('the Mac is awake, yet it sends no review request; a status check '
        'reserves nothing; the event task reviews', () async {
      await startAgent();
      final e = await h.run('Finished routine work.');
      eventDelivered(e);
      await h.completion(e);
      final r = await until(eventIdFor(e.id), waiting);
      expect(r['claim_wait'], ReviewClaims.eventTask);
      // An interactive conversation checks status first (Cycle 66: 21 s
      // after the completion, before the event task's call).
      final look = await h.tool('get_pending_handoff', {});
      expect(look['action'], 'wait');
      expect(look['instructions'], contains('reserved nothing'));
      expect(ReviewClaims(state).active(e.id), isNull);
      final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
      expect(p['action'], 'review');
      final token = (p['review_coordination'] as Map)['review_token'];
      expect(
        ReviewClaims(state).active(e.id)!['holder'],
        ReviewClaims.eventTask,
      );
      // The task works (reads evidence): the conversation still waits.
      await h.tool('get_review_evidence', {'execution_id': e.id});
      expect((await h.tool('get_pending_handoff', {}))['action'], 'wait');
      await review(e, token);
      await settle();
      // No review request reached the owner's conversation (at most the
      // report of the event task's review).
      expect(agent!.record(eventIdFor(e.id))!['notification'], isNot('review'));
      expect(h.store.read(e)!['review'], containsPair('status', 'reviewed'));
    });

    test('an event task that never starts does not block the review: the '
        'conversation\'s second unchanged check takes it, fenced', () async {
      final e = await complete();
      eventDelivered(e);
      final first = await h.tool('get_pending_handoff', {});
      expect(first['action'], 'wait');
      final second = await h.tool('get_pending_handoff', {});
      expect(second['action'], 'review');
      final token = (second['review_coordination'] as Map)['review_token'];
      // The task arrives late: the review is held, it waits.
      final late = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
      expect(late['action'], 'wait');
      await review(e, token);
      expect(h.store.read(e)!['review'], containsPair('status', 'reviewed'));
    });
  });

  test('concurrent local and cloud: while the Mac delivers, the event '
      'handler waits; never two reviews', () async {
    await startAgent();
    final e = await complete();
    await until(eventIdFor(e.id), delivered);
    final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect(p['action'], 'wait');
    expect(ReviewClaims(state).active(e.id)!['holder'], ReviewClaims.local);
  });

  test(
    'delivery stages: GitHub publication and a fetch are never delivery',
    () {
      final d = deliveryStatus(
        finishedAt: 't1',
        evidenceAt: 't1',
        event: {
          'channel': 'github:pr_opened',
          'published': {'at': 't2', 'url': 'https://github.com/x/y/pull/1'},
          'acknowledged_at': 't3',
        },
        handoff: {
          'state': 'waiting',
          'error': 'Waiting: the displays are asleep',
        },
        claim: const {},
        record: {
          'review': {'status': 'not_reviewed'},
          'notification': {
            'state': 'sent',
            'channel': 'terminal-notifier',
            'at': 't1',
          },
        },
        successorId: null,
        successorAt: null,
        nextBlocker: null,
        cloud: {
          'status': 'blocked',
          'reason': 'no scheduled-task check for 850 min',
        },
      );
      final s = {
        for (final x in (d['stages'] as List).cast<Map>()) x['id']: x['state'],
      };
      expect(s, {
        'completed': 'done',
        'evidence': 'done',
        'published': 'done',
        'subscription': 'none',
        'webhook': 'none',
        'fetched': 'done',
        'claimed': 'none',
        'delivered': 'waiting',
        'owner': 'mac_only',
        'review': 'pending',
        'work_report': 'none',
        'proposed': 'none',
        'next': 'none',
        'report': 'none',
      });
      expect(
        d['blocker'],
        allOf(
          contains('local handoff waiting: Waiting: the displays are asleep'),
          contains('fetched the event at t3 but recorded no review'),
          contains('scheduled-task fallback blocked'),
        ),
      );
    },
  );
}
