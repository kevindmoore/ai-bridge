import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_mac.dart';
import 'support_review.dart';

const _url = handoffUrl;

/// The Mac's session around the fake Chrome, plus the opt-in display
/// wake: records power commands; declaring user activity wakes the
/// displays and, within the user's password delay, lifts the lock screen.
class _Mac extends FakeMac {
  bool passwordRequired = false;
  final power = <String>[];

  Future<void> runPower(List<String> args) async {
    power.add(args.join(' '));
    if (args.contains('-u')) {
      asleep = false;
      if (!passwordRequired) locked = false;
    }
    if (args.contains('displaysleepnow')) asleep = true;
  }
}

void main() {
  ChromeChat chat(_Mac mac, {bool wake = false}) => ChromeChat(
    helper: '/nonexistent',
    conversationUrl: _url,
    windows: mac,
    runHelper: mac.helper,
    power: mac.runPower,
    readyTimeout: const Duration(milliseconds: 200),
    poll: const Duration(milliseconds: 10),
    wakeDisplays: wake,
  );

  group('session classification and opt-in wake', () {
    test('locked, asleep and screen saver are told apart', () {
      expect(ChromeChat.sessionBlock({'screen_locked': false}), isNull);
      expect(
        ChromeChat.sessionBlock({'screen_locked': true}),
        'the screen is locked',
      );
      expect(
        ChromeChat.sessionBlock({
          'screen_locked': true,
          'all_displays_asleep': true,
        }),
        'the displays are asleep',
      );
      expect(
        ChromeChat.sessionBlock({'screen_locked': true, 'screensaver': true}),
        'the screen saver is running',
      );
    });

    test('default: never wakes anything, just waits', () async {
      final mac = _Mac()..asleep = true;
      expect(
        await chat(mac).unavailable(),
        contains('the displays are asleep; the handoff waits'),
      );
      expect(mac.power, isEmpty);
    });

    test('opt-in wake: displays woken, delivered, put back to sleep', () async {
      final mac = _Mac()..asleep = true;
      final c = chat(mac, wake: true);
      expect(await c.unavailable(), isNull);
      final r = await c.deliver('Handoff', 'evt-1', 'demo');
      expect(r.submitted, isTrue);
      expect(mac.power, [
        '/usr/bin/caffeinate -u -t 5',
        '/usr/bin/pmset displaysleepnow',
      ]);
      expect(mac.asleep, isTrue, reason: 'displays are off again');
    });

    test(
      'opt-in wake never gets past a password: waits, no repeated waking',
      () async {
        final mac = _Mac()
          ..asleep = true
          ..passwordRequired = true
          ..locked = true;
        final c = chat(mac, wake: true);
        expect(await c.unavailable(), contains('requires your password'));
        expect(await c.unavailable(), contains('waits until you are back'));
        expect(
          mac.power.where((p) => p.contains('caffeinate')),
          hasLength(1),
          reason: 'not retried within 30 min',
        );
      },
    );

    test(
      'opt-in wake is never used for a screen saver or a manually locked screen',
      () async {
        final saver = _Mac()..saver = true;
        expect(
          await chat(saver, wake: true).unavailable(),
          contains('screen saver'),
        );
        final locked = _Mac()..locked = true;
        expect(
          await chat(locked, wake: true).unavailable(),
          contains('the screen is locked'),
        );
        expect([...saver.power, ...locked.power], isEmpty);
      },
    );
  });

  group('agent', () {
    late Harness h;
    late _Mac mac;
    late ChatgptHandoffAgent agent;

    setUp(() async {
      h = await Harness.create();
      mac = _Mac();
      ChatgptHandoffAgent.enable(
        h.config.stateDir,
        HandoffSettings(conversationUrl: _url),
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
        settings: HandoffSettings(conversationUrl: _url),
        channel: chat(mac),
        retryDelays: const [Duration(milliseconds: 50)],
        sessionRecheck: const Duration(milliseconds: 100),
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

    Future<String> complete() async {
      final e = await h.run('Finished while the Mac was away.');
      await h.completion(e);
      return eventIdFor(e.id);
    }

    test('display sleep: the handoff waits (no attempts counted), then is '
        'delivered exactly once when the user is back', () async {
      mac.asleep = true;
      await start();
      final id = await complete();
      final w = await until(id, 'waiting');
      expect(w['error'], contains('displays are asleep'));
      expect(w['attempts'] ?? 0, 0);
      expect(w['submitted'], isNot(true));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(
        agent.record(id)!['state'],
        'waiting',
        reason: 'still waiting, never failed',
      );
      expect(mac.submitted, isEmpty);
      mac.asleep = false; // The user returns.
      final d = await until(id, 'delivered');
      expect(d['submitted'], isTrue);
      expect(d['attempts'], 1);
      expect(mac.submitted, hasLength(1));
      await agent.scan();
      expect(mac.submitted, hasLength(1));
    });

    test(
      'a screen saver that starts during an attempt does not count as a failure',
      () async {
        await start();
        mac.saver = true; // Starts right before delivery: inspect fails.
        final id = await complete();
        final w = await until(id, 'waiting');
        expect(w['error'], contains('screen saver'));
        mac.saver = false;
        final d = await until(id, 'delivered');
        expect(mac.submitted, hasLength(1));
        expect(d['attempts'], 1);
      },
    );

    test('a long-locked session never expires the handoff: still waiting after '
        'many rechecks, delivered once when unlocked', () async {
      mac.locked = true;
      await start();
      final id = await complete();
      await until(id, 'waiting');
      await Future<void>.delayed(const Duration(milliseconds: 800));
      final w = agent.record(id)!;
      expect(w['state'], 'waiting');
      expect(w['attempts'] ?? 0, 0);
      expect(mac.submitted, isEmpty);
      mac.locked = false;
      await until(id, 'delivered');
      expect(mac.submitted, hasLength(1));
    });

    test(
      'an agent restart while waiting resumes the wait; nothing duplicates',
      () async {
        mac.asleep = true;
        await start();
        final id = await complete();
        await until(id, 'waiting');
        await agent.stop();
        mac.asleep = false;
        await start();
        await until(id, 'delivered');
        await agent.scan();
        expect(mac.submitted, hasLength(1));
      },
    );
  });
}
