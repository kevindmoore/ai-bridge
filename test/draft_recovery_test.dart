import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

/// The 1,621-character "draft" of 2026-10-27 (Cycles 30 to 37): the
/// Bridge's own review request, which a failed entry left in the composer
/// (ChatGPT's editor kept it when its accessibility value was cleared). The
/// Bridge recognizes its own text only by an exact digest of a message it
/// recorded, resumes or replaces it, and never sends or changes anything
/// else; an owner's draft blocks only the local copy, never the cloud
/// review, its approval request or the Work-chat report.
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
      notify: (title, message) async {},
      log: (_) {},
    );
    await agent!.start();
  }

  Future<void> restartAgent() async {
    await agent!.stop();
    await startAgent();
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

  /// One delivered and reviewed cycle: the Bridge window exists.
  Future<void> warmUp() async {
    final first = await complete();
    await until(eventIdFor(first.id), delivered);
    await h.call('set_review_status', {
      'execution_id': first.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    mac.submits.clear();
  }

  Future<Map> notification(Execution e) async =>
      ((await h.monitor.summary(e))['delivery'] as Map)['notification'] as Map;

  test('an owner draft of exactly the review request\'s length is never sent '
      'or changed; across agent and browser restarts the obligation waits, '
      'and the monitor names the real blocker', () async {
    await startAgent();
    await warmUp();
    final e = await complete('Cycle 36 work.');
    final id = eventIdFor(e.id);
    // The owner's text, as long as the Bridge's message would be.
    final message = (await until(id, (r) => r['attempts'] != null));
    expect(message, isNotEmpty);
    await until(id, delivered);
    final length = mac.bridge!.posted.last.length;
    mac.submits.clear();
    final owner = 'o' * length;
    mac.bridge!.composer = owner;
    final next = await complete('Cycle 37 work.');
    final nid = eventIdFor(next.id);
    final r = await until(nid, (r) => '${r['error']}'.contains('draft'));
    expect(r['state'], 'waiting');
    expect('${r['error']}', contains('ownership not verified'));
    await restartAgent();
    mac.restart();
    await settle();
    expect(mac.bridge!.composer, owner, reason: 'never modified');
    expect(mac.submitted, isEmpty, reason: 'never sent');
    expect(agent!.record(nid)!['state'], 'waiting');
    final n = await notification(next);
    expect((n['local_blocker'] as Map)['kind'], 'owner_draft');
    final stages = {
      for (final s
          in (((await h.monitor.summary(next))['delivery'] as Map)['stages']
                  as List)
              .cast<Map>())
        '${s['id']}': s,
    };
    expect(stages['local_copy']!['state'], 'blocked');
    // The owner sends or clears it: the handoff goes out, once.
    mac.bridge!.composer = null;
    await until(nid, delivered);
    expect(mac.submitted, hasLength(1));
  });

  test('the Bridge\'s own text left by a failed entry is resumed: sent once '
      'as it is, after an agent restart and a browser restart', () async {
    await startAgent();
    await warmUp();
    mac.enterLeavesText = true;
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, (r) => r['state'] == 'waiting');
    final left = mac.bridge!.composer;
    expect(left, isNotNull, reason: 'the failed entry left the message');
    expect(mac.submitted, isEmpty);
    expect(
      agent!.ownTexts.keys,
      contains(FakeChrome.digest(left!)),
      reason: 'recorded before it was entered',
    );
    // Durable: a new agent and a restarted Chrome still recognize it.
    mac.enterLeavesText = false;
    await agent!.stop();
    mac.restart();
    await startAgent();
    final r = await until(id, delivered);
    expect(r['method'], startsWith('resumed'));
    expect(mac.submitted, [left], reason: 'exactly once, never re-entered');
    expect(mac.bridge!.composer, isNull);
    await agent!.scan();
    await settle();
    expect(mac.submitted, hasLength(1));
  });

  test('an older Bridge message restored in the composer is replaced by the '
      'current one; the old one is never posted again', () async {
    await startAgent();
    await warmUp();
    final a = await complete('Cycle 35 work.');
    await until(eventIdFor(a.id), delivered);
    final old = mac.bridge!.posted.last;
    await h.call('set_review_status', {
      'execution_id': a.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });
    // ChatGPT restores the already-delivered message as a draft.
    mac
      ..bridge!.composer = old
      ..submits.clear();
    final b = await complete('Cycle 36 work.');
    final r = await until(eventIdFor(b.id), delivered);
    expect(r['superseded_own_text'], FakeChrome.digest(old));
    expect(mac.submitted, hasLength(1));
    expect(mac.submitted.single, contains(eventIdFor(b.id)));
    expect(mac.bridge!.posted.where((m) => m == old), hasLength(1));
  });

  test('its own message is never resent when its marker is already in the '
      'conversation: uncertain, for the owner to reconcile', () async {
    await startAgent();
    await warmUp();
    mac.enterLeavesText = true;
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, (r) => r['state'] == 'waiting');
    // It may have gone out after all (its marker is in the conversation).
    mac
      ..enterLeavesText = false
      ..bridge!.posted.add('quoted: $id');
    final r = await until(id, (r) => r['state'] == 'uncertain');
    expect('${r['note']}', contains('reconcile $id'));
    expect(mac.submitted, isEmpty);
    expect(mac.bridge!.composer, isNotNull, reason: 'left as it is');
  });

  test('with an owner draft blocking the local copy, the cloud review records '
      'the approval request, protected work stays stopped, the Work-chat '
      'report is recorded, and each notification fact is separate', () async {
    await startAgent();
    await warmUp();
    mac.bridge!.composer = 'my notes for later';
    mac.locked = true;
    final e = await complete('Cycle 37 work.');
    final id = eventIdFor(e.id);
    await until(id, (r) => r['state'] == 'waiting');
    final p = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect(p['action'], 'review', reason: '${p['instructions']}');
    final out = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation': 'Authorize a default-off client experiment.',
      'review_token': (p['review_coordination'] as Map)['review_token'],
    });
    final decisionId = out['decision_id'] as String;
    final after = await h.tool('get_pending_handoff', {'source': 'mcp_event'});
    expect(after['action'], isNot(anyOf('start_next_cycle', 'review')));
    await h.tool('record_owner_report', {
      'execution_id': e.id,
      'summary': 'Accepted; owner decision $decisionId required.',
      'decision_id': decisionId,
    });
    mac.locked = false;
    await until(id, (r) => '${r['error']}'.contains('draft'));
    final n = await notification(e);
    expect(n['states'], {
      'execution_completed': true,
      'review_completed': true,
      'owner_approval_required': true,
      'report_generated': true,
      'report_posted_work_chat': true,
      'local_report_pending': true,
      'local_report_delivered': false,
      'local_report_superseded': false,
      'owner_decision_resolved': false,
    });
    expect(n['decision_id'], decisionId);
    expect((n['local_blocker'] as Map)['kind'], 'owner_draft');
    expect(
      (agent!.record(id)!['report_of'] as Map)['decision_id'],
      decisionId,
      reason: 'the owed report survives the failed attempts',
    );
    expect(mac.submitted, isEmpty);
    expect(mac.bridge!.composer, 'my notes for later');
    await h.call('resolve_user_decision', {
      'decision_id': decisionId,
      'user_request': 'I authorize the default-off experiment.',
    });
    expect(
      ((await notification(e))['states'] as Map)['owner_decision_resolved'],
      isTrue,
    );
  });

  test('the ledger is seeded from earlier records: a message an older agent '
      'left is recognized by exact digest only', () async {
    await startAgent();
    await warmUp();
    final e = await complete();
    final id = eventIdFor(e.id);
    await until(id, delivered);
    final sent = mac.bridge!.posted.last;
    // An older agent kept no ledger.
    await agent!.stop();
    File('$state/chatgpt_handoff/own_texts.json').deleteSync();
    await startAgent();
    expect(agent!.ownTexts.keys, contains(FakeChrome.digest(sent)));
    expect(
      agent!.ownTexts.keys,
      isNot(
        contains(FakeChrome.digest('${sent.substring(0, sent.length - 1)}X')),
      ),
      reason: 'one character different is not the Bridge\'s',
    );
    expect(
      agent!.ownTexts.keys,
      isNot(contains(FakeChrome.digest(sent.substring(1)))),
    );
  });

  test('a user window with exactly the Bridge window\'s frame: only the '
      'Bridge window is moved, and only it is raised and typed into', () async {
    await startAgent();
    await warmUp();
    final bridge = mac.bridge!;
    final user = mac.order.firstWhere((w) => w != bridge);
    mac.frames[user.id] = mac.frameOf(bridge);
    final userFrame = List.of(mac.frameOf(user));
    final e = await complete();
    await until(eventIdFor(e.id), delivered);
    expect(mac.ops, contains('bounds ${bridge.id}'));
    expect(mac.ops, isNot(contains('bounds ${user.id}')));
    expect(mac.frameOf(user), userFrame);
    expect(mac.submits.map((s) => s.$1), [bridge.id]);
  });
}
