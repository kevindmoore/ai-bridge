import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/delivery_status.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// Review ownership versus report delivery (Cycles 32 and 33, 2026-10-27).
/// One review, by whichever path holds the claim; one report of its outcome
/// to the owner's conversation, through the local handoff, when that
/// review was made elsewhere (the MCP Events automation runs in its own
/// ChatGPT chat). An approval the review requires travels in that report
/// with its decision id. Delivery is "delivered" only when the Bridge saw
/// the message in the owner's conversation.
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

  Future<void> startAgent({Set<String>? projects}) async {
    agent = ChatgptHandoffAgent(
      state,
      settings: HandoffSettings(
        conversationUrl: handoffUrl,
        projects: projects,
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
      notify: (title, message) async {},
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

  bool delivered(Map<String, Object?> r) => r['state'] == 'delivered';
  Future<void> settle() =>
      Future<void>.delayed(const Duration(milliseconds: 400));

  Future<Execution> complete([String text = 'Finished routine work.']) async {
    final e = await h.run(text);
    await h.completion(e);
    return e;
  }

  Future<Map<String, Object?>> event() =>
      h.tool('get_pending_handoff', {'source': 'mcp_event'});

  /// The MCP Events automation's review, recorded with its token.
  Future<Map<String, Object?>> eventReview(
    Execution e, {
    bool decision = false,
  }) async {
    final p = await event();
    expect(p['action'], 'review', reason: '${p['instructions']}');
    return h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      if (decision) ...{
        'user_decision_required': true,
        'decision_kind': 'judgment',
        'decision_operation':
            'Approve a scoped material-clause completeness policy; options: '
            'approve, or keep the current rule.',
      },
      'review_token': (p['review_coordination'] as Map)['review_token'],
    });
  }

  Future<Map<String, Map>> stages(Execution e) async => {
    for (final x
        in (((await h.monitor.summary(e))['delivery'] as Map)['stages'] as List)
            .cast<Map>())
      '${x['id']}': x,
  };

  Future<Map> notification(Execution e) async =>
      ((await h.monitor.summary(e))['delivery'] as Map)['notification'] as Map;

  test('Cycle 32: a draft blocks the local handoff, the MCP Events automation '
      'reviews and requires approval; the approval request is reported to '
      'the owner\'s conversation once the draft is gone', () async {
    // An earlier cycle reviewed in the owner's conversation (it opens the
    // Bridge's window), then the owner leaves a draft there.
    await startAgent();
    final first = await complete();
    await until(eventIdFor(first.id), delivered);
    await h.call('set_review_status', {
      'execution_id': first.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    mac
      ..bridge!.draft = true
      ..submits.clear();
    final e = await complete('Cycle 32 work.');
    final id = eventIdFor(e.id);
    await until(id, (r) => '${r['error']}'.contains('draft'));
    // 2. MCP Events wins the review (the local path could not deliver).
    final out = await eventReview(e, decision: true);
    final decisionId = out['decision_id'] as String;
    expect(decisionId, startsWith('dec-${e.id}-'));
    // Review complete and approval required are recorded; the report is
    // owed, not delivered.
    var s = await stages(e);
    expect(s['decision']!['state'], 'owner_approval_required');
    expect(s['report']!['state'], 'pending');
    expect((await notification(e))['decision_id'], decisionId);
    expect(mac.submitted, isEmpty, reason: 'the draft is never overwritten');
    // The owner clears the draft: exactly one report, carrying the request.
    mac.bridge!.draft = false;
    final r = await until(id, delivered);
    expect(r['notification'], 'report');
    expect((r['report_of'] as Map)['decision_id'], decisionId);
    expect(mac.submitted, hasLength(1));
    final text = mac.submitted.single;
    expect(text, contains('MCP Events automation in its own ChatGPT chat'));
    expect(text, contains('OWNER APPROVAL REQUIRED: decision $decisionId'));
    expect(text, contains('material-clause completeness policy'));
    expect(text, contains('resolve_user_decision'));
    expect(text, contains('Do not review it again'));
    s = await stages(e);
    expect(s['report']!['state'], 'delivered');
    final summary = await h.tool('get_execution_summary', {
      'execution_id': e.id,
    });
    expect((summary['notification'] as Map)['state'], 'delivered');
    expect((summary['notification'] as Map)['decision_id'], decisionId);
    expect((await notification(e))['confirmed'], isTrue);
    // Repeated event delivery and rescans: no second review or report.
    expect((await event())['action'], isNot('review'));
    await agent!.scan();
    await settle();
    expect(mac.submitted, hasLength(1));
    // 12. The owner resolves the decision after the notification.
    await h.call('resolve_user_decision', {
      'decision_id': decisionId,
      'user_request': 'I approve the scoped material-clause policy.',
    });
    expect((await stages(e))['decision']!['state'], 'done');
    expect(mac.submitted, hasLength(1));
  });

  test(
    'Cycle 33: the local handoff wins; the MCP Events run waits, and no '
    'report is owed (the review happens in the owner\'s conversation)',
    () async {
      await startAgent();
      final e = await complete();
      await until(eventIdFor(e.id), delivered);
      final p = await event();
      expect(p['action'], 'wait');
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await agent!.scan();
      await settle();
      expect(mac.submitted, hasLength(1), reason: 'the review request only');
      expect((await stages(e))['report']!['state'], 'delivered');
    },
  );

  test(
    'locked Mac: an event review that was already continued is history '
    '(superseded, never sent); an uncontinued one is reported after '
    'unlock and a temporary failure is retried without a second review',
    () async {
      mac.locked = true;
      await startAgent();
      final e = await complete();
      final id = eventIdFor(e.id);
      await until(id, (r) => r['state'] == 'waiting');
      await eventReview(e);
      final next = h.manager.start('demo', 'The next cycle.', follows: e.id);
      await h.manager.waitFor(next.id, const Duration(seconds: 30));
      await until(id, (r) => r['state'] == 'superseded');
      expect((await stages(e))['report']!['state'], 'superseded');
      // The successor's own completion, reviewed in the cloud, is the current
      // state: reported once the Mac is usable.
      await h.completion(h.manager.get(next.id)!);
      final nid = eventIdFor(next.id);
      await until(nid, (r) => r['state'] == 'waiting');
      await eventReview(h.manager.get(next.id)!);
      // 10. Unlocked but offline: retried, never re-reviewed.
      mac
        ..online = false
        ..locked = false;
      await until(nid, (r) => (r['attempts'] as int? ?? 0) >= 1);
      expect(mac.submitted, isEmpty);
      mac.online = true;
      final r = await until(nid, delivered);
      expect(r['notification'], 'report');
      expect(mac.submitted.single, contains(next.id));
      expect(
        ReviewClaims(state).read(next.id)['history'] as List,
        hasLength(2),
        reason: 'one claim and one recorded review; delivery took no claim',
      );
    },
  );

  test(
    '3, 6, 9. near-simultaneous paths review once; a Bridge restart '
    'between review and report keeps the owed report; it goes out once',
    () async {
      mac.asleep = true;
      await startAgent();
      final e = await complete();
      final id = eventIdFor(e.id);
      await until(id, (r) => r['state'] == 'waiting');
      // Both event paths arrive together: one review token.
      final both = await Future.wait([event(), event()]);
      final tokens = [
        for (final p in both)
          (p['review_coordination'] as Map?)?['review_token'],
      ].whereType<int>().toSet();
      expect(tokens, hasLength(1));
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': tokens.single,
      });
      await h.restart();
      h.monitor
        ..events = h.events
        ..completions = h.store
        ..automation = h.automation;
      await agent!.stop();
      await startAgent();
      expect((await stages(e))['report']!['state'], 'pending');
      mac.asleep = false;
      await until(id, delivered);
      await agent!.scan();
      await settle();
      expect(mac.submitted, hasLength(1));
    },
  );

  group('cloud-only workflow (no local browser in the loop)', () {
    Future<Map<String, Object?>> report(Execution e, String summary) => h.tool(
      'record_owner_report',
      {'execution_id': e.id, 'summary': summary},
    );

    test('a project the conversation does not serve gets no local handoff; '
        'the event run reviews, launches exactly one successor and records '
        'its Work-chat report once', () async {
      h.autonomy.enable('demo', by: 'test');
      mac.chrome = false; // Chrome closed, too: it must not matter.
      await startAgent(projects: {'other'});
      final e = await complete('Self-test style work.');
      await settle();
      expect(agent!.record(eventIdFor(e.id)), isNull);
      final p = await event();
      expect(p['instructions'], contains('record_owner_report'));
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': (p['review_coordination'] as Map)['review_token'],
      });
      final next = await event();
      expect(next['action'], 'start_next_cycle');
      expect(next['instructions'], contains('never waits for the owner'));
      Future<ToolOutput> launch() => h.call('run_claude_task', {
        'assignment': 'The authorized next cycle, launched from the cloud.',
        'follows_execution_id': e.id,
      });
      final outs = await Future.wait([launch(), launch()]);
      final succ = {for (final o in outs) o.structured['execution_id']};
      expect(succ, hasLength(1), reason: 'exactly one successor');
      await h.manager.waitFor('${succ.single}', const Duration(seconds: 30));
      final first = await report(
        e,
        'Accepted; successor ${succ.single} launched.',
      );
      expect(first['repeats'], 0);
      final again = await report(
        e,
        'Accepted; successor ${succ.single} launched.',
      );
      expect(again['repeats'], 1);
      final n = await notification(e);
      expect(n['state'], 'unconfirmed');
      expect(n['detail'], contains('Posted in the MCP Events Work chat'));
      expect(n['confirmed'], isFalse, reason: 'a statement is not receipt');
      expect(mac.submitted, isEmpty);
    });

    test('an approval stop: protected work blocks, the approval request is '
        'reported in the Work chat, the local copy stays owed behind a draft '
        'across a restart, and the owner acting on it is the observable '
        'receipt', () async {
      h.autonomy.enable('demo', by: 'test');
      await startAgent();
      final warm = await complete();
      await until(eventIdFor(warm.id), delivered);
      await h.call('set_review_status', {
        'execution_id': warm.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      mac
        ..bridge!.draft = true
        ..submits.clear();
      final e = await complete('Work that needs the owner.');
      await until(eventIdFor(e.id), (r) => '${r['error']}'.contains('draft'));
      final decided = await eventReview(e, decision: true);
      final id = decided['decision_id'] as String;
      final stop = await event();
      expectScopedDecision(stop);
      // Work that depends on the judgment waits for it; independent next
      // cycles would proceed with it excluded (2026-10-30, Cycle 66).
      await expectLater(
        h.call('run_claude_task', {
          'assignment': 'Proceed without the owner.',
          'follows_execution_id': e.id,
          'depends_on_decisions': [id],
        }),
        throwsA(isA<ToolError>()),
      );
      await h.tool('record_owner_report', {
        'execution_id': e.id,
        'summary': 'Approval needed: $id (material-clause policy).',
        'decision_id': id,
      });
      var n = await notification(e);
      expect(n['state'], 'unconfirmed');
      expect(
        n['detail'],
        contains('copy for your project conversation is waiting'),
      );
      expect(n['owner_acted'], isFalse);
      await h.restart();
      h.monitor
        ..events = h.events
        ..completions = h.store
        ..automation = h.automation;
      n = await notification(e);
      expect((n['work_chat_report'] as Map)['decision_id'], id);
      await h.call('resolve_user_decision', {
        'decision_id': id,
        'user_request': 'I approve the material-clause policy.',
      });
      n = await notification(e);
      expect(n['owner_acted'], isTrue);
      expect(mac.submitted, isEmpty, reason: 'the draft is never overwritten');
    });
  });

  test('11. without a local handoff the Bridge cannot confirm any report: '
      'unconfirmed, never delivered', () {
    final n = notificationOutcome(
      reviewed: true,
      reviewer: ReviewClaims.eventTask,
      route: 'mcp_event',
      handoff: null,
      decision: {'id': 'dec-x', 'kind': 'judgment', 'state': 'pending'},
      successorId: null,
      destination: null,
    );
    expect(n['state'], 'unconfirmed');
    expect(n['confirmed'], isFalse);
    expect(n['decision_required'], isTrue);
    expect(n['detail'], contains('its own ChatGPT chat'));
  });
}
