import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_chrome.dart';
import 'support_review.dart';

const _a = 'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15';
const _b = 'https://chatgpt.com/c/7bcd3e19-33d1-94fa-92cb-35b3c2396e26';

void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('handoff-url-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  File config([Map<String, Object?> extra = const {}]) =>
      File('${tmp.path}/bridge.json')..writeAsStringSync(
        jsonEncode({
          'port': 8787,
          'projects': [],
          'chatgpt_handoff': {
            'conversation_url': _a,
            'response_timeout_minutes': 30,
          },
          ...extra,
        }),
      );

  group('validation and persistence', () {
    test('only exact regular conversation links are accepted', () {
      expect(HandoffSettings.validUrl(_a), isTrue);
      for (final bad in [
        'http://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
        'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15/',
        'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15?model=x',
        'https://chatgpt.com/g/g-123/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
        'https://evil.example/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
        'https://chatgpt.com/c/short',
        'https://chatgpt.com/',
        '',
      ]) {
        expect(HandoffSettings.validUrl(bad), isFalse, reason: bad);
      }
    });

    test('an invalid URL changes nothing', () {
      final f = config();
      final before = f.readAsStringSync();
      final stamp = f.lastModifiedSync();
      expect(
        () => updateConversationUrl(f.path, 'https://chatgpt.com/c/x'),
        throwsArgumentError,
      );
      expect(f.readAsStringSync(), before);
      expect(f.lastModifiedSync(), stamp);
    });

    test('a new URL is persisted; other settings and file mode are kept', () {
      final f = config({
        'relay': {'mode': 'ssh_vps'},
        'autonomy_note': 'kept',
      });
      Process.runSync('chmod', ['600', f.path]);
      expect(updateConversationUrl(f.path, _b), _a);
      final j = jsonDecode(f.readAsStringSync()) as Map;
      expect(j['chatgpt_handoff'], {
        'conversation_url': _b,
        'response_timeout_minutes': 30,
      });
      expect(j['relay'], {'mode': 'ssh_vps'});
      expect(j['autonomy_note'], 'kept');
      expect(f.statSync().mode & 0x1ff, 0x180, reason: 'still 600');
      expect(File('${f.path}.tmp').existsSync(), isFalse);
    });

    test('an unchanged URL is not rewritten', () async {
      final f = config();
      final stamp = f.lastModifiedSync();
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(updateConversationUrl(f.path, _a), _a);
      expect(f.lastModifiedSync(), stamp);
    });

    test('CLI: show, update (old and new), unchanged, invalid', () async {
      final f = config();
      Future<ProcessResult> cli(List<String> a) => Process.run('dart', [
        'run',
        'bin/chatgpt_handoff.dart',
        'url',
        ...a,
        '--config',
        f.path,
      ]);
      expect('${(await cli([])).stdout}'.trim(), _a);
      final up = await cli([_b]);
      expect(up.exitCode, 0);
      expect('${up.stdout}', contains('Old: $_a'));
      expect('${up.stdout}', contains('New: $_b'));
      expect('${(await cli([_b])).stdout}', contains('Unchanged: $_b'));
      final bad = await cli(['https://chatgpt.com/c/nope']);
      expect(bad.exitCode, 64);
      expect('${bad.stderr}', contains('not changed'));
      expect('${(await cli([])).stdout}'.trim(), _b);
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  group('running agent', () {
    late Harness h;
    late FakeChrome chrome;
    late ChatgptHandoffAgent agent;
    late File cfg;

    setUp(() async {
      h = await Harness.create();
      chrome = FakeChrome();
      cfg = config();
      ChatgptHandoffAgent.enable(
        h.config.stateDir,
        HandoffSettings(conversationUrl: _a),
        by: 'test',
      );
      agent = ChatgptHandoffAgent(
        h.config.stateDir,
        settings: HandoffSettings(conversationUrl: _a),
        channel: ChromeChat(
          helper: '/nonexistent',
          conversationUrl: _a,
          windows: chrome,
          runHelper: chrome.helper,
          poll: const Duration(milliseconds: 20),
        ),
        retryDelays: const [Duration(milliseconds: 50)],
        log: (_) {},
      );
      await agent.start();
      agent.watchConfig(cfg.path, every: const Duration(milliseconds: 100));
    });
    tearDown(() async {
      await agent.stop();
      await h.shutdown();
      h.dispose();
    });

    Future<void> until(bool Function() ok) async {
      for (var i = 0; i < 100 && !ok(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(ok(), isTrue);
    }

    Future<Execution> finish(String prompt) async {
      final e = await h.run(prompt);
      await h.completion(e);
      return e;
    }

    test(
      'switches live (no restart); later handoffs go to the new conversation',
      () async {
        final first = await finish('Handoff before the change.');
        await until(
          () => agent.record(eventIdFor(first.id))?['state'] == 'delivered',
        );
        expect(chrome.submittedUrls, [_a]);

        updateConversationUrl(cfg.path, _b);
        await until(() => agent.settings.conversationUrl == _b);
        final beat = ChatgptHandoffAgent.readJson(
          '${h.config.stateDir}/chatgpt_handoff/agent.json',
        );
        expect(beat['conversation_url'], _b, reason: 'status sees the new URL');

        final second = await finish('Handoff after the change.');
        await until(
          () => agent.record(eventIdFor(second.id))?['state'] == 'delivered',
        );
        expect(chrome.submittedUrls, [_a, _b]);
        expect(agent.record(eventIdFor(second.id))!['conversation_url'], _b);
        expect(
          agent.record(eventIdFor(first.id))!['conversation_url'],
          _a,
          reason: 'history kept',
        );
      },
    );

    test('an invalid URL written into the config is ignored', () async {
      final j = jsonDecode(cfg.readAsStringSync()) as Map<String, dynamic>;
      j['chatgpt_handoff'] = {'conversation_url': 'https://example.com/c/abc'};
      cfg.writeAsStringSync(jsonEncode(j));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      expect(agent.settings.conversationUrl, _a);
    });

    test('submitted and uncertain handoffs are never resent after a change; '
        'one that never started goes to the new URL once', () async {
      final sent = await finish('Already delivered before the change.');
      await until(
        () => agent.record(eventIdFor(sent.id))?['state'] == 'delivered',
      );
      await agent.stop();
      // An interrupted delivery (uncertain) and one that never began.
      final interrupted = await finish('Interrupted while sending.');
      final waiting = await finish('Waiting for its first attempt.');
      String path(Execution e) =>
          '${h.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(e.id)}.json';
      for (final (e, state) in [
        (interrupted, 'delivering'),
        (waiting, 'waiting'),
      ]) {
        ChatgptHandoffAgent.writeJson(path(e), {
          'event_id': eventIdFor(e.id),
          'execution_id': e.id,
          'project_id': 'demo',
          'state': state,
          'attempts': state == 'delivering' ? 1 : 0,
          'conversation_url': _a,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        });
      }
      updateConversationUrl(cfg.path, _b);
      agent = ChatgptHandoffAgent(
        h.config.stateDir,
        settings: HandoffSettings.fromJson(
          (jsonDecode(cfg.readAsStringSync()) as Map)['chatgpt_handoff']
              as Map<String, dynamic>,
        )!,
        channel: ChromeChat(
          helper: '/nonexistent',
          conversationUrl: _b,
          windows: chrome,
          runHelper: chrome.helper,
        ),
        retryDelays: const [Duration(milliseconds: 50)],
        log: (_) {},
      );
      await agent.start();
      await until(
        () => agent.record(eventIdFor(waiting.id))?['state'] == 'delivered',
      );
      await agent.scan();
      await agent.retry(eventIdFor(sent.id));
      await agent.retry(eventIdFor(interrupted.id));
      expect(agent.record(eventIdFor(interrupted.id))!['state'], 'uncertain');
      expect(chrome.submittedUrls, [
        _a,
        _b,
      ], reason: 'one each: never a duplicate');
      expect(agent.record(eventIdFor(waiting.id))!['conversation_url'], _b);
    });
  });
}
