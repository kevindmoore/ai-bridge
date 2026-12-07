import 'dart:async';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// A browser stand-in: records messages and answers as configured.
class FakeChannel implements ChatChannel {
  final messages = <String>[];

  /// Runs while "delivering" (ChatGPT can act before the helper returns).
  Future<void> Function()? during;
  DeliveryResult Function() answer = () =>
      DeliveryResult(submitted: true, confirmed: true, responseFinished: true);

  @override
  Future<DeliveryResult> deliver(
    String message,
    String marker,
    String projectId,
  ) async {
    final r = answer();
    if (r.submitted) messages.add(message);
    await during?.call();
    return r;
  }
}

/// The ChatGPT handoff on the isolated demo project (fake `claude`, fake
/// browser): one handoff per completion, tracking ChatGPT's follow-up from
/// the bridge's records, pause/stop, failures, restarts and the allowance.
void main() {
  late Harness h;
  late FakeChannel chat;
  late ChatgptHandoffAgent agent;
  const url = 'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15';

  ChatgptHandoffAgent newAgent() => ChatgptHandoffAgent(
    h.config.stateDir,
    settings: HandoffSettings(conversationUrl: url),
    channel: chat,
    retryDelays: const [Duration(milliseconds: 50), Duration(milliseconds: 50)],
    log: (_) {},
  );

  Future<Map<String, Object?>> waitRecord(
    String eventId,
    bool Function(Map<String, Object?> r) done, {
    bool scan = false,
  }) async {
    for (var i = 0; i < 200; i++) {
      if (scan) await agent.scan();
      final r = agent.record(eventId);
      if (r != null && done(r)) return r;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return agent.record(eventId) ?? {};
  }

  Future<Execution> finish(String prompt) async {
    final e = await h.run(prompt);
    await h.completion(e);
    return e;
  }

  setUp(() async {
    h = await Harness.create();
    chat = FakeChannel();
    ChatgptHandoffAgent.enable(
      h.config.stateDir,
      HandoffSettings(conversationUrl: url),
      by: 'test',
    );
    agent = newAgent();
    await agent.start();
  });
  tearDown(() async {
    await agent.stop();
    await h.shutdown();
    h.dispose();
  });

  test(
    'a completion produces exactly one concise handoff (event driven)',
    () async {
      final e = await finish('Handoff me. MODE=edit please.');
      final id = eventIdFor(e.id);
      // No manual scan: the agent reacts to the bridge's completion event.
      final r = await waitRecord(id, (r) => r['state'] == 'delivered');
      expect(r['state'], 'delivered');
      expect(chat.messages, hasLength(1));
      final m = chat.messages.single;
      expect(m, contains(e.id));
      expect(m, contains('get_completion_event (event_id "$id")'));
      expect(m, contains('completion report'));
      expect(m, contains('set_review_status'));
      expect(m, contains('follows_execution_id="${e.id}"'));
      expect(m, isNot(contains('\n')));
      // Concise enough to type quickly, with room for the completion report
      // request (the same bound as the autonomous message).
      expect(m.length, lessThan(1600));
      // Duplicates: rescans, a restart and a re-touched event do nothing.
      await agent.scan();
      await agent.stop();
      agent = newAgent();
      await agent.start();
      File(
        '${h.config.stateDir}/completion_events/$id.json',
      ).setLastModifiedSync(DateTime.now());
      await agent.scan();
      expect(chat.messages, hasLength(1));
    },
  );

  test(
    'ChatGPT follow-up is read from the bridge: review, then one successor',
    () async {
      h.batches.start('demo', maxCycles: 3);
      final e = await finish('First cycle for the handoff. MODE=edit please.');
      final id = eventIdFor(e.id);
      await waitRecord(id, (r) => r['state'] == 'delivered');
      // What ChatGPT does in the conversation, through the bridge's tools.
      await h.tool('get_completion_event', {'event_id': id});
      expect(
        (await waitRecord(
          id,
          (r) => r['state'] == 'acknowledged',
          scan: true,
        ))['state'],
        'acknowledged',
      );
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      final reviewed = await waitRecord(
        id,
        (r) => r['state'] == 'reviewed',
        scan: true,
      );
      expect((reviewed['review'] as Map)['status'], 'reviewed');
      final next = await h.call('run_claude_task', {
        'assignment': 'Second cycle started by ChatGPT after its review.',
        'follows_execution_id': e.id,
      });
      final nextId = next.structured['execution_id'] as String;
      final done = await waitRecord(
        id,
        (r) => r['state'] == 'continued',
        scan: true,
      );
      expect(done['next_execution_id'], nextId);
      // Exactly one successor: a second continuation is refused.
      await expectLater(
        h.call('run_claude_task', {
          'assignment': 'Duplicate continuation attempt.',
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      await h.manager.waitFor(nextId, const Duration(seconds: 30));
      // The successor's own completion gets its own (single) handoff.
      await h.completion(h.manager.get(nextId)!);
      await waitRecord(
        eventIdFor(nextId),
        (r) => r['state'] == 'delivered',
        scan: true,
      );
      expect(chat.messages, hasLength(2));
    },
  );

  test('pause and stop never block the review handoff', () async {
    // Paused while the task runs: it finishes and is delivered for review.
    final a = h.manager.start(
      'demo',
      'Runs, then the user pauses. MODE=replay',
    );
    for (
      var i = 0;
      i < 100 && h.manager.get(a.id)!.state != ExecutionState.running;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await h.call('pause_automation', {'project': 'demo'});
    await h.manager.waitFor(a.id, const Duration(seconds: 60));
    await h.completion(h.manager.get(a.id)!);
    final ra = await waitRecord(
      eventIdFor(a.id),
      (r) => r['state'] == 'delivered',
      scan: true,
    );
    // Pause and Stop control continuation only: the review request is
    // still delivered, once each.
    expect(ra['state'], 'delivered', reason: '${ra['reason']}');
    await h.automation.resume(
      'demo',
      by: 'test',
      userRequest: 'resume for the stop part',
    );
    final b = h.manager.start('demo', 'Runs, then the user stops. MODE=replay');
    for (
      var i = 0;
      i < 100 && h.manager.get(b.id)!.state != ExecutionState.running;
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    await h.call('stop_automation', {'project': 'demo'});
    // Stop Automation never cancels: the task finishes normally.
    await h.manager.waitFor(b.id, const Duration(seconds: 60));
    expect(h.manager.get(b.id)!.state, ExecutionState.completed);
    await h.completion(h.manager.get(b.id)!);
    final rb = await waitRecord(
      eventIdFor(b.id),
      (r) => r['state'] == 'delivered',
      scan: true,
    );
    expect(rb['state'], 'delivered');
    await agent.scan();
    expect(chat.messages.where((m) => m.contains(a.id)), hasLength(1));
    expect(chat.messages.where((m) => m.contains(b.id)), hasLength(1));
  });

  test('a busy composer or unavailable browser waits safely, never sending '
      'and never giving up', () async {
    chat.answer = () => DeliveryResult(
      submitted: false,
      retryable: true,
      error: 'not ready (composer_empty: contains a draft — never overwritten)',
    );
    final e = await finish('Composer is busy. MODE=edit please.');
    final r = await waitRecord(
      eventIdFor(e.id),
      (r) => ((r['attempts'] as int?) ?? 0) >= 4,
    );
    expect(r['state'], 'waiting', reason: 'past any former retry limit');
    expect(r['submitted'], isNot(true));
    expect(r['error'], contains('never overwritten'));
    expect(chat.messages, isEmpty);
    // Once the browser is ready, the next scheduled retry delivers it
    // exactly once.
    chat.answer = () => DeliveryResult(submitted: true, confirmed: true);
    final again = await waitRecord(
      eventIdFor(e.id),
      (r) => r['state'] == 'delivered',
    );
    expect(again['state'], 'delivered');
    expect(
      await agent.retry(eventIdFor(e.id)),
      containsPair('state', 'delivered'),
    );
    expect(chat.messages, hasLength(1));
  });

  test(
    'restarts: pending handoffs are delivered, interrupted ones never resent',
    () async {
      await agent.stop();
      // Completes while no agent runs.
      final e = await finish(
        'Completes while the agent is down. MODE=edit please.',
      );
      agent = newAgent();
      await agent.start();
      final r = await waitRecord(
        eventIdFor(e.id),
        (r) => r['state'] == 'delivered',
        scan: true,
      );
      expect(r['state'], 'delivered');
      // An agent that died mid-delivery: the message may have gone out.
      await agent.stop();
      final f = await finish('Interrupted delivery. MODE=edit please.');
      final path =
          '${h.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(f.id)}.json';
      ChatgptHandoffAgent.writeJson(path, {
        'event_id': eventIdFor(f.id),
        'execution_id': f.id,
        'project_id': 'demo',
        'state': 'delivering',
        'created_at': DateTime.now().toUtc().toIso8601String(),
      });
      agent = newAgent();
      await agent.start();
      expect(agent.record(eventIdFor(f.id))!['state'], 'uncertain');
      await agent.scan();
      expect(chat.messages, hasLength(1));
    },
  );

  test(
    'enabled once: more than three completions each get one handoff, across restarts',
    () async {
      final ids = <String>[];
      for (var i = 0; i < 5; i++) {
        final e = await finish(
          'Completion number $i in a row. MODE=edit please.',
        );
        ids.add(eventIdFor(e.id));
        await waitRecord(
          ids.last,
          (r) => r['state'] == 'delivered',
          scan: true,
        );
        if (i == 2) {
          // Agent restart (as after a Mac restart): still enabled, no repeats.
          await agent.stop();
          agent = newAgent();
          await agent.start();
        }
      }
      expect(chat.messages, hasLength(5));
      for (var i = 0; i < 5; i++) {
        expect(chat.messages[i], contains(ids[i]));
      }
      expect(agent.control['enabled'], true);
      expect(agent.control['delivered'], 5);
      // Enabling again while on changes nothing (no re-authorization).
      final before = agent.control['enabled_at'];
      ChatgptHandoffAgent.enable(
        h.config.stateDir,
        HandoffSettings(conversationUrl: url),
        by: 'again',
      );
      expect(agent.control['enabled_at'], before);
      await agent.scan();
      expect(chat.messages, hasLength(5));
    },
  );

  test(
    'disable takes effect immediately, even for a handoff waiting to retry',
    () async {
      chat.answer = () => DeliveryResult(
        submitted: false,
        retryable: true,
        error: 'browser busy',
      );
      await agent.stop();
      agent = ChatgptHandoffAgent(
        h.config.stateDir,
        settings: HandoffSettings(conversationUrl: url),
        channel: chat,
        retryDelays: const [Duration(seconds: 1), Duration(seconds: 1)],
        log: (_) {},
      );
      await agent.start();
      final e = await finish(
        'Waiting when the user disables. MODE=edit please.',
      );
      final id = eventIdFor(e.id);
      await waitRecord(id, (r) => r['state'] == 'waiting', scan: true);
      ChatgptHandoffAgent.disable(h.config.stateDir, reason: 'test');
      chat.answer = () => DeliveryResult(submitted: true, confirmed: true);
      final r = await waitRecord(id, (r) => r['state'] == 'held');
      expect(r['reason'], 'handoff was disabled');
      expect(chat.messages, isEmpty);
    },
  );

  test('a backlog skips executions ChatGPT already handled', () async {
    await agent.stop();
    final e = await finish(
      'Handled while the agent was down. MODE=edit please.',
    );
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
    });
    agent = newAgent();
    await agent.start();
    final r = await waitRecord(
      eventIdFor(e.id),
      (r) => r['state'] == 'held',
      scan: true,
    );
    expect(r['reason'], contains('already handled in ChatGPT'));
    expect(chat.messages, isEmpty);
  });

  test(
    'a review recorded while the delivery is still finishing counts',
    () async {
      late String execId;
      chat.during = () async {
        await h.call('get_completion_event', {'execution_id': execId});
        await h.call('set_review_status', {
          'execution_id': execId,
          'status': 'reviewed',
        });
      };
      final e = h.manager.start(
        'demo',
        'ChatGPT answers fast. MODE=edit please.',
      );
      execId = e.id;
      await h.manager.waitFor(e.id, const Duration(seconds: 30));
      await h.completion(h.manager.get(e.id)!);
      final r = await waitRecord(
        eventIdFor(e.id),
        (r) => r['state'] == 'reviewed',
        scan: true,
      );
      expect(r['state'], 'reviewed');
      expect(r['acknowledged_at'], isNotNull);
    },
  );

  test(
    'a submitted message is never submitted again, even unconfirmed',
    () async {
      chat.answer = () => DeliveryResult(
        submitted: true,
        confirmed: false,
        error: 'not confirmed',
      );
      final e = await finish('Submitted but not confirmed. MODE=edit please.');
      final r = await waitRecord(
        eventIdFor(e.id),
        (r) => r['state'] == 'delivered',
        scan: true,
      );
      expect(r['message_confirmed'], false);
      expect((await agent.retry(eventIdFor(e.id)))!['state'], 'delivered');
      await agent.scan();
      expect(chat.messages, hasLength(1));
    },
  );

  test('history and disabled state: nothing is handed off', () async {
    ChatgptHandoffAgent.disable(h.config.stateDir, reason: 'test');
    final e = await finish('Completes while disabled. MODE=edit please.');
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await agent.scan();
    expect(agent.record(eventIdFor(e.id)), isNull);
    // Re-enabling does not hand off completions from before.
    ChatgptHandoffAgent.enable(
      h.config.stateDir,
      HandoffSettings(conversationUrl: url),
      by: 'test',
    );
    await agent.scan();
    expect(agent.record(eventIdFor(e.id)), isNull);
    expect(chat.messages, isEmpty);
  });

  test('no answer yet: stays tracked as delivered (no time limit), never '
      'resent; a later review is still picked up', () async {
    final e = await finish('Nobody answers yet. MODE=edit please.');
    await waitRecord(
      eventIdFor(e.id),
      (r) => r['state'] == 'delivered',
      scan: true,
    );
    await Future<void>.delayed(const Duration(milliseconds: 700));
    await agent.scan();
    expect(agent.record(eventIdFor(e.id))!['state'], 'delivered');
    expect(chat.messages, hasLength(1));
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    final r = await waitRecord(
      eventIdFor(e.id),
      (r) => r['state'] == 'reviewed',
      scan: true,
    );
    expect(r['review'], containsPair('status', 'reviewed'));
    expect(chat.messages, hasLength(1));
  });

  test('settings: only an exact regular conversation link', () {
    expect(
      () => HandoffSettings.fromJson({
        'conversation_url': 'https://chatgpt.com/',
      }),
      throwsArgumentError,
    );
    expect(
      () => HandoffSettings.fromJson({
        'conversation_url':
            'https://evil.example/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
      }),
      throwsArgumentError,
    );
    expect(HandoffSettings.fromJson(null), isNull);
  });
}
