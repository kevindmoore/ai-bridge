import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_chrome.dart';
import 'support_review.dart';

/// The Bridge-managed ChatGPT window: handoffs never depend on, navigate or
/// type into the user's own tabs, and the user's context is given back.
void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('bridge-window-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  ChromeChat chat(
    FakeChrome f, {
    Duration ready = const Duration(seconds: 2),
    String url = handoffUrl,
  }) => ChromeChat(
    helper: '/nonexistent',
    conversationUrl: url,
    stateDir: tmp.path,
    windows: f,
    runHelper: f.helper,
    readyTimeout: ready,
    poll: const Duration(milliseconds: 20),
  );

  Future<DeliveryResult> send(ChromeChat c, [String m = 'handoff']) =>
      c.deliver(m, 'evt-x', 'demo');

  /// The user's windows exactly as they were (ids, pages, selected tabs).
  String userState(FakeChrome f) => [
    for (final w in f.order.where((w) => w.name != ManagedWindow.windowName))
      '${w.id}:${w.active}:${w.tabs.map((t) => t.$2).join(',')}:${w.draft}',
  ].join('|');

  test('1-3. the user\'s only ChatGPT tab shows another conversation: a '
      'named Bridge window is made; the user\'s tab is untouched', () async {
    final f = FakeChrome();
    final before = userState(f);
    final c = chat(f);
    final r = await send(c);
    expect(r.submitted, isTrue);
    expect(f.ops.where((o) => o == 'create'), hasLength(1));
    expect(f.bridge!.name, ManagedWindow.windowName);
    expect(f.bridge!.url, handoffUrl);
    expect(f.submits.single.$1, f.bridge!.id);
    expect(userState(f), before, reason: 'never navigated or changed');
    expect(f.ops.where((o) => o.startsWith('navigate')), isEmpty);
    final rec = c.managed.read();
    expect(rec['window_id'], f.bridge!.id);
    expect(rec['last_resolved'], 'created');
    expect(rec['state'], 'available');
  });

  test('4. the Bridge window is reused, never duplicated', () async {
    final f = FakeChrome();
    final c = chat(f);
    await send(c, 'first');
    await send(c, 'second');
    await send(chat(f), 'third (a new agent process)');
    expect(f.ops.where((o) => o == 'create'), hasLength(1));
    expect(
      f.order.where((w) => w.name == ManagedWindow.windowName),
      hasLength(1),
    );
    expect(f.submits.map((s) => s.$1).toSet(), {f.bridge!.id});
    expect(c.managed.read()['last_resolved'], 'reused');
  });

  test(
    '5. the Bridge window closed: made again once on the next handoff',
    () async {
      final f = FakeChrome();
      final c = chat(f);
      await send(c);
      f.order.remove(f.bridge);
      final r = await send(c);
      expect(r.submitted, isTrue);
      expect(f.ops.where((o) => o == 'create'), hasLength(2));
      expect(
        f.order.where((w) => w.name == ManagedWindow.windowName),
        hasLength(1),
      );
    },
  );

  test(
    '6-8. several user ChatGPT tabs and windows, one even showing the '
    'configured conversation with a draft: none is used or changed',
    () async {
      final f = FakeChrome([
        FakeWindow(1, [(11, otherConversation), (12, handoffUrl)], active: 12)
          ..draft = true,
        FakeWindow(2, [(21, 'https://chatgpt.com/c/aaaa-bbbb-cccc-dddd-eeee')]),
        FakeWindow(3, [(31, 'https://example.com/docs')]),
      ]);
      final before = userState(f);
      final r = await send(chat(f));
      expect(r.submitted, isTrue);
      expect(f.submits.single.$1, f.bridge!.id, reason: 'never a user window');
      expect(userState(f), before);
      expect(
        f.order.first.id,
        f.bridge!.id,
        reason: 'left in front for ChatGPT\'s report',
      );
    },
  );

  test('9-10. a draft or a running reply in the Bridge window: not sent, '
      'retried later, never overwritten', () async {
    final f = FakeChrome();
    final c = chat(f, ready: const Duration(milliseconds: 100));
    await send(c, 'first');
    f.bridge!.draft = true;
    var r = await send(c, 'second');
    expect(r.submitted, isFalse);
    expect(r.retryable, isTrue);
    expect(r.error, contains('composer_empty'));
    f.bridge!
      ..draft = false
      ..generating = true;
    r = await send(c, 'second');
    expect(r.submitted, isFalse);
    expect(r.error, contains('not_generating'));
    f.bridge!.generating = false;
    r = await send(c, 'second');
    expect(r.submitted, isTrue);
    expect(f.submits.map((s) => s.$2), ['first', 'second']);
  });

  test('11. Chrome in the background and the Bridge window minimized: shown '
      'for the handoff and left in front with the conversation (the report '
      'is visible)', () async {
    final f = FakeChrome();
    final c = chat(f);
    await send(c, 'first');
    f
      ..frontApp = otherAppPid
      ..bridge!.minimized = true;
    final r = await send(c, 'second');
    expect(r.submitted, isTrue);
    expect(f.frontApp, chromePid);
    expect(f.order.first.id, f.bridge!.id);
    expect(f.bridge!.minimized, isFalse);
    expect(f.bridge!.url, handoffUrl);
    expect(c.lastRestore, containsPair('kept_in_front', true));
  });

  test('after a confirmed handoff the user may switch away: nothing pulls '
      'the Bridge window forward again until the next handoff', () async {
    final f = FakeChrome();
    final c = chat(f);
    await send(c, 'first');
    final fronts = f.ops.where((o) => o.startsWith('front')).length;
    // The user goes back to their own window and app.
    await f.raise(chromePid, 1);
    f.frontApp = otherAppPid;
    await c.observe(); // What the agent's heartbeat does.
    expect(f.ops.where((o) => o.startsWith('front')), hasLength(fronts));
    expect(f.frontApp, otherAppPid);
    expect(f.order.first.id, 1);
    await send(c, 'a later completion');
    expect(f.order.first.id, f.bridge!.id, reason: 'its own notification');
  });

  test('12. Chrome restarted: the named window is adopted (session restore) '
      'or made once', () async {
    final f = FakeChrome();
    final c = chat(f);
    await send(c, 'first');
    f.restart();
    await send(c, 'after restore');
    expect(f.ops.where((o) => o == 'create'), hasLength(1));
    expect(c.managed.read()['last_resolved'], 'adopted');
    f.restart(restoreNames: false);
    await send(c, 'after a plain restart');
    expect(f.ops.where((o) => o == 'create'), hasLength(2));
    expect(
      f.order.where((w) => w.name == ManagedWindow.windowName),
      hasLength(1),
    );
  });

  test(
    '13. configured URL changed: only the Bridge window is pointed at it',
    () async {
      const next = 'https://chatgpt.com/c/7bcd3e19-33d1-94fa-92cb-35b3c2396e26';
      final f = FakeChrome([
        FakeWindow(1, [(11, handoffUrl)]), // the user also has the old one
      ]);
      final c = chat(f);
      await send(c, 'old');
      final before = userState(f);
      c.conversationUrl = next;
      final r = await send(c, 'new');
      expect(r.submitted, isTrue);
      expect(f.submittedUrls, [handoffUrl, next]);
      expect(f.ops.where((o) => o == 'navigate ${f.bridge!.id}'), hasLength(1));
      expect(userState(f), before);
      expect(f.ops.where((o) => o == 'create'), hasLength(1));
    },
  );

  test('the user took the Bridge window over (another page): left to them, '
      'unnamed; a new Bridge window is made', () async {
    final f = FakeChrome();
    final c = chat(f);
    await send(c);
    final old = f.bridge!;
    old.tabs = [(old.active, otherConversation)];
    final r = await send(c, 'again');
    expect(r.submitted, isTrue);
    expect(old.name, '');
    expect(old.url, otherConversation, reason: 'never navigated back');
    expect(f.bridge!.id, isNot(old.id));
    expect(c.managed.read()['relinquished'], hasLength(1));
  });

  test('18. a handoff that does not go out (draft in the Bridge window) '
      'gives the user\'s front app, window and tab back, verified', () async {
    final f = FakeChrome([
      FakeWindow(1, [
        (11, otherConversation),
        (12, 'https://x.example'),
      ], active: 12),
      FakeWindow(2, [(21, 'https://y.example')]),
    ]);
    final c = chat(f, ready: const Duration(milliseconds: 100));
    await send(c, 'first'); // Creates the Bridge window, left in front.
    // The user is back in their window 1 (tab 12), then in another app.
    await f.raise(chromePid, 1);
    f
      ..frontApp = otherAppPid
      ..bridge!.draft = true;
    final r = await send(c, 'blocked');
    expect(r.submitted, isFalse);
    expect(f.order.first.id, 1);
    expect(f.order.first.active, 12);
    expect(f.frontApp, otherAppPid);
    expect(c.lastRestore, containsPair('restored', true));
    expect(f.submits, hasLength(1));
  });

  test('sent but not confirmed (uncertain): the user\'s context is given '
      'back', () async {
    final f = FakeChrome();
    final c = ChromeChat(
      helper: '/nonexistent',
      conversationUrl: handoffUrl,
      stateDir: tmp.path,
      windows: f,
      runHelper: (args) async => args.first == 'submit'
          ? {'ok': false, 'submitted': true, 'message_confirmed': false}
          : f.helper(args),
      poll: const Duration(milliseconds: 20),
    );
    final r = await send(c);
    expect(r.submitted, isTrue);
    expect(r.confirmed, isFalse);
    expect(c.lastRestore, containsPair('restored', true));
    expect(f.frontApp, otherAppPid);
  });

  test('live regression: the Bridge window cannot be raised (several '
      'windows and displays): nothing typed, the user\'s context restored, '
      'retried later', () async {
    final f = FakeChrome([
      FakeWindow(1, [(11, otherConversation)]),
      FakeWindow(2, [(21, 'https://y.example')]),
    ]);
    final c = chat(f);
    await send(c, 'first');
    await f.raise(chromePid, 1);
    f
      ..frontApp = otherAppPid
      ..raiseFails = true;
    final r = await send(c, 'second');
    expect(r.submitted, isFalse);
    expect(r.retryable, isTrue);
    expect(r.error, contains('could not be brought to the front'));
    expect(f.submits, hasLength(1));
    expect(f.order.first.id, 1);
    expect(f.frontApp, otherAppPid);
    f.raiseFails = false;
    expect((await send(c, 'second')).submitted, isTrue);
  });

  test('creation impossible or Chrome not scriptable: nothing sent, a '
      'retryable reason, no window storm', () async {
    final f = FakeChrome()..createFails = true;
    final c = chat(f);
    for (var i = 0; i < 3; i++) {
      final r = await send(c);
      expect(r.submitted, isFalse);
      expect(r.retryable, isTrue);
      expect(r.error, contains('could not be created'));
    }
    expect(
      f.ops.where((o) => o == 'create'),
      hasLength(3),
      reason: 'one per attempt',
    );
    expect(c.managed.read()['state'], 'unavailable');
    f.scriptable = false;
    expect((await send(c)).error, contains('could not be scripted'));
    f
      ..scriptable = true
      ..createFails = false;
    expect((await send(c)).submitted, isTrue);
  });

  test('already handled: Chrome is not touched at all (no window made, '
      'nothing brought forward)', () async {
    final f = FakeChrome();
    final c = chat(f)..beforeSubmit = () async => 'already handled';
    final r = await send(c);
    expect(r.submitted, isFalse);
    expect(r.error, contains('already handled'));
    expect(f.submits, isEmpty);
    expect(f.ops, isEmpty);
    expect(f.frontApp, otherAppPid);
  });

  test('the recheck right before Send still stops it', () async {
    final f = FakeChrome();
    var calls = 0;
    final c = chat(f)
      ..beforeSubmit = () async => ++calls == 1 ? null : 'review recorded';
    final r = await send(c);
    expect(r.submitted, isFalse);
    expect(r.error, contains('review recorded'));
    expect(f.submits, isEmpty);
    expect(c.lastRestore, containsPair('restored', true));
  });

  test('Chrome not running: local path unavailable, nothing opened', () async {
    final f = FakeChrome()..running = false;
    final r = await send(chat(f));
    expect(r.localUnavailable, isTrue);
    expect(f.ops, isEmpty);
  });

  test('signed out or a dialog: reported, not sent', () async {
    final f = FakeChrome()..signedOut = true;
    final c = chat(f, ready: const Duration(milliseconds: 100));
    expect((await send(c)).error, contains('signed_in'));
    f
      ..signedOut = false
      ..dialog = true;
    expect((await send(c)).error, contains('no_dialog'));
    expect(f.submits, isEmpty);
  });

  group('agent with the Bridge window', () {
    late Harness h;
    late FakeChrome f;
    late ChatgptHandoffAgent agent;

    setUp(() async {
      h = await Harness.create();
      f = FakeChrome();
      ChatgptHandoffAgent.enable(
        h.config.stateDir,
        HandoffSettings(conversationUrl: handoffUrl),
        by: 'test',
      );
    });
    tearDown(() async {
      await agent.stop();
      await h.shutdown();
      h.dispose();
    });

    Future<void> start() async {
      agent = ChatgptHandoffAgent(
        h.config.stateDir,
        settings: HandoffSettings(conversationUrl: handoffUrl),
        channel: ChromeChat(
          helper: '/nonexistent',
          conversationUrl: handoffUrl,
          stateDir: h.config.stateDir,
          windows: f,
          runHelper: f.helper,
          readyTimeout: const Duration(milliseconds: 200),
          poll: const Duration(milliseconds: 20),
        ),
        retryDelays: const [Duration(milliseconds: 50)],
        log: (_) {},
      );
      await agent.start();
    }

    Future<Map<String, Object?>> until(String id, String state) async {
      for (var i = 0; i < 100; i++) {
        final r = agent.record(id);
        if (r?['state'] == state) return r!;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      return agent.record(id) ?? {};
    }

    test('14-17. completion while the user works in another conversation: '
        'one submission in the Bridge window, restore recorded; a failed '
        'first attempt never blocks the next (own claim); agent restart '
        'reuses the window', () async {
      f.createFails = true;
      await start();
      final e = await h.run('Finished while the user is elsewhere.');
      await h.completion(e);
      final id = eventIdFor(e.id);
      for (var i = 0; i < 60; i++) {
        if (((agent.record(id)?['attempts'] as int?) ?? 0) >= 2) break;
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(agent.record(id)!['state'], 'waiting');
      expect(
        ReviewClaims.ownerOf(ReviewClaims(h.config.stateDir).read(e.id)),
        ReviewClaims.local,
      );
      f.createFails = false;
      final d = await until(id, 'delivered');
      expect(d['review_token'], 1, reason: 'its own claim, continued');
      expect((d['restore'] as Map)['kept_in_front'], isTrue);
      expect(f.submits, hasLength(1));
      await agent.scan();
      expect(f.submits, hasLength(1), reason: 'exactly once');

      await agent.stop();
      await start(); // Agent restart.
      final e2 = await h.run('Second completion after an agent restart.');
      await h.completion(e2);
      await until(eventIdFor(e2.id), 'delivered');
      expect(
        f.ops.where((o) => o == 'create').length,
        greaterThanOrEqualTo(2),
        reason: 'failed attempts plus the one that worked',
      );
      expect(f.submits.map((s) => s.$1).toSet(), {f.bridge!.id});
      expect(
        f.order.where((w) => w.name == ManagedWindow.windowName),
        hasLength(1),
      );
    });

    test('a failed handoff ChatGPT already reviewed is never sent', () async {
      final e = await h.run('Reviewed before any delivery.');
      await h.completion(e);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await start();
      final r = await until(eventIdFor(e.id), 'held');
      expect('${r['reason']}', contains('already handled'));
      expect(f.submits, isEmpty);
    });

    test('an uncertain handoff is never resent automatically', () async {
      final e = await h.run('Interrupted while sending.');
      await h.completion(e);
      ChatgptHandoffAgent.writeJson(
        '${h.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(e.id)}.json',
        {
          'event_id': eventIdFor(e.id),
          'execution_id': e.id,
          'project_id': 'demo',
          'state': 'delivering',
          'created_at': DateTime.now().toUtc().toIso8601String(),
        },
      );
      await start();
      expect(agent.record(eventIdFor(e.id))!['state'], 'uncertain');
      await agent.retry(eventIdFor(e.id));
      await agent.scan();
      expect(f.submits, isEmpty);
    });
  });
}
