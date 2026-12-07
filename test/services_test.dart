import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// A browser stand-in for the handoff agent.
class _Chat implements ChatChannel {
  final messages = <String>[];
  @override
  Future<DeliveryResult> deliver(String m, String marker, String p) async {
    messages.add(m);
    return DeliveryResult(submitted: true, confirmed: true);
  }
}

/// Unit-level checks of the background services: crash tracking, the
/// agent's exclusive lock, the launchd job definition, the agent's
/// recovery of handoffs after downtime and the unified status.
void main() {
  late Directory tmp;
  setUp(() => tmp = Directory.systemTemp.createTempSync('bridge-svc-'));
  tearDown(() => tmp.deleteSync(recursive: true));

  group('ServiceGuard', () {
    ServiceGuard guard(List<Duration> slept, {int loop = 3}) => ServiceGuard(
      tmp.path,
      'server',
      settings: ServiceSettings(crashLoopStarts: loop),
      sleep: (d) async => slept.add(d),
    );

    void previousRunDied() {
      final g = guard([]);
      // A run that never recorded a clean stop, by a process now gone.
      File(g.path)
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '{"state":"running","pid":999999,"started_at":"x",'
          '"crashes":${_crashes(g)}}',
        );
    }

    test('a clean stop is not a crash; a vanished run is', () async {
      final slept = <Duration>[];
      expect(await guard(slept).begin(), isNull);
      guard(slept).stopped('test');
      expect(await guard(slept).begin(), isNull);
      expect(guard(slept).read()['crashes'], isEmpty);
      expect(slept, isEmpty);

      previousRunDied();
      expect(await guard(slept).begin(), isNull);
      expect(guard(slept).read()['crashes'], hasLength(1));
      expect(slept, [const Duration(seconds: 5)], reason: 'bounded backoff');
      expect(guard(slept).read()['state'], 'running');
      final log = File('${tmp.path}/logs/services.log').readAsStringSync();
      expect(log, contains('exited unexpectedly'));
      expect(log, contains('restarting after 5 s backoff'));
    });

    test('backoff doubles and is capped', () {
      expect(ServiceGuard.backoff(0), Duration.zero);
      expect(ServiceGuard.backoff(2), const Duration(seconds: 10));
      expect(ServiceGuard.backoff(4), const Duration(seconds: 40));
      expect(ServiceGuard.backoff(10), const Duration(seconds: 120));
    });

    test('a crash loop stops restarts until ./bridge up resets it', () async {
      final slept = <Duration>[];
      for (var i = 0; i < 2; i++) {
        previousRunDied();
        expect(await guard(slept).begin(), isNull);
      }
      previousRunDied();
      final why = await guard(slept).begin();
      expect(why, contains('3 unexpected exits'));
      expect(guard(slept).read()['state'], 'crash_loop');
      ServiceGuard.reset(tmp.path, 'server');
      expect(guard(slept).read()['crashes'], isEmpty);
      expect(await guard(slept).begin(), isNull);
    });

    test('blocked (permission or configuration) is recorded', () {
      guard([]).blocked('Accessibility is not granted');
      expect(guard([]).read(), containsPair('state', 'blocked'));
      expect(
        File('${tmp.path}/logs/services.log').readAsStringSync(),
        contains('BLOCKED: Accessibility is not granted'),
      );
    });
  });

  group('AgentLock', () {
    test('one owner; a stale lock is taken over', () async {
      final lock = AgentLock(tmp.path);
      expect(lock.acquire(), isTrue);
      expect(lock.owner(), pid);
      lock.release();
      // A live process that looks like another agent holds the lock.
      final other = await Process.start('/bin/bash', [
        '-c',
        'exec -a chatgpt_handoff_other sleep 30',
      ]);
      File(lock.path).writeAsStringSync('${other.pid}');
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(lock.owner(), other.pid);
      expect(lock.acquire(), isFalse, reason: 'never two agents');
      other.kill(ProcessSignal.sigkill);
      await other.exitCode;
      expect(lock.acquire(), isTrue, reason: 'the owner is gone');
      lock.release();
      expect(File(lock.path).existsSync(), isFalse);
    });
  });

  group('Launchd job definition', () {
    Launchd l({bool atLogin = true}) => Launchd(
      stateDir: tmp.path,
      settings: ServiceSettings(
        labelPrefix: 'com.example.t',
        startAtLogin: atLogin,
      ),
      root: '/repo',
      configPath: '/repo/config/bridge.json',
      home: '/Users/u',
    );

    test('server and agent plists', () async {
      final server = l().plist(serverService);
      expect(server, contains('<string>com.example.t.server</string>'));
      expect(
        server,
        contains(
          '<string>/repo/build/bridge_launcher_server</string>\n'
          '    <string>/repo/build/bridge_server</string>',
        ),
        reason: 'a stable identity for everything the server starts',
      );
      expect(
        server,
        contains('<key>AbandonProcessGroup</key><true/>'),
        reason: 'Claude Code tasks survive a stop',
      );
      expect(
        server,
        contains('<key>SuccessfulExit</key><false/>'),
        reason: 'restarted only after an unexpected exit',
      );
      expect(
        server,
        contains('<key>BRIDGE_SERVICE</key><string>server</string>'),
      );
      expect(server, isNot(contains('ANTHROPIC')));
      final agent = l().plist(agentService);
      expect(
        agent,
        contains(
          '<string>/repo/build/bridge_launcher</string>\n'
          '    <string>/repo/build/chatgpt_handoff</string>',
        ),
        reason: 'the stable launcher holds the Accessibility grant',
      );
      final f = File('${tmp.path}/a.plist')..writeAsStringSync(agent);
      final lint = await Process.run('plutil', ['-lint', f.path]);
      expect(lint.exitCode, 0, reason: '${lint.stdout}');
    });

    test('permission identities: separate, stable launchers; the server '
        'never runs under the Accessibility-granted one', () {
      final server = l().programArguments(serverService);
      final agent = l().programArguments(agentService);
      expect(server.first, '/repo/build/bridge_launcher_server');
      expect(agent.first, '/repo/build/bridge_launcher');
      expect(server, isNot(contains('/repo/build/bridge_launcher')));
      expect(server[1], '/repo/build/bridge_server');
      expect(agent[1], '/repo/build/chatgpt_handoff');
    });

    test('a Dart rebuild never rebuilds a launcher (their identities, and '
        'what macOS decided for them, survive)', () {
      final script = File('bridge').readAsStringSync();
      final build = script.substring(
        script.indexOf('build() {'),
        script.indexOf('swift_build() {'),
      );
      final dart = build
          .split('\n')
          .where((l) => l.contains('dart compile exe'))
          .toList();
      expect(dart, hasLength(4)); // bridge_server, bridge_test, chatgpt_handoff, claude_channel
      for (final l in dart) {
        expect(l, isNot(contains('launcher')));
      }
      // Launchers are rebuilt only when their Swift source changed.
      expect(
        build,
        contains(
          'swift_build "\$DIR/tool/launcher/bridge_launcher.swift" '
          '"\$DIR/build/bridge_launcher_server"',
        ),
      );
      expect(
        script,
        contains('if [ ! -x "\$2" ] || [ "\$1" -nt "\$2" ]; then'),
      );
    });

    test('a service under its launcher is still the job\'s process (never '
        'mistaken for one started from a terminal)', () {
      final launcher = parentPid(pid)!;
      JobState job(int? p) => JobState(loaded: true, pid: p, state: 'running');
      expect(ownedByJob(job(pid), pid), isTrue, reason: 'the job itself');
      expect(ownedByJob(job(launcher), pid), isTrue, reason: 'its child');
      expect(ownedByJob(job(launcher), launcher), isTrue);
      expect(ownedByJob(job(999999), pid), isFalse);
      expect(ownedByJob(null, pid), isFalse);
    });

    test('start at login decides where the plist lives', () {
      expect(
        l().plistPath(serverService),
        '/Users/u/Library/LaunchAgents/com.example.t.server.plist',
      );
      expect(
        l(atLogin: false).plistPath(serverService),
        '${tmp.path}/launchd/com.example.t.server.plist',
      );
    });
  });

  group('agent recovery after downtime', () {
    late Harness h;
    late _Chat chat;
    const url = 'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15';
    setUp(() async {
      h = await Harness.create();
      chat = _Chat();
      ChatgptHandoffAgent.enable(
        h.config.stateDir,
        HandoffSettings(conversationUrl: url),
        by: 'test',
      );
    });
    tearDown(() async {
      await h.shutdown();
      h.dispose();
    });
    ChatgptHandoffAgent agent() => ChatgptHandoffAgent(
      h.config.stateDir,
      settings: HandoffSettings(conversationUrl: url),
      channel: chat,
      retryDelays: const [Duration(milliseconds: 50)],
      log: (_) {},
    );
    String rec(String id) =>
        '${h.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(id)}.json';

    test('completions while the agent was down: history is superseded, never '
        'replayed; sent, uncertain or reviewed ones are not resent', () async {
      final down = await h.run('Finished while the agent was down.');
      await h.completion(down);
      // Records an agent left behind when it died.
      Future<Execution> left(String state, {bool submitted = false}) async {
        final e = await h.run('Execution whose handoff was $state.');
        await h.completion(e);
        ChatgptHandoffAgent.writeJson(rec(e.id), {
          'event_id': eventIdFor(e.id),
          'execution_id': e.id,
          'project_id': 'demo',
          'state': state,
          'submitted': submitted,
          'attempts': 1,
          'created_at': DateTime.now().toUtc().toIso8601String(),
        });
        return e;
      }

      final pending = await left('pending');
      final waiting = await left('waiting');
      final delivering = await left('delivering');
      final sent = await left('delivered', submitted: true);
      final reviewed = await left('waiting');
      await h.call('set_review_status', {
        'execution_id': reviewed.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      final a = agent();
      await a.start();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      String m(Execution e) => e.id;
      // Never-sent review requests the project has moved on from (a newer
      // execution exists) are superseded, kept as audit and never sent:
      // no backlog replay after downtime (2026-10-30).
      for (final e in [down, pending, waiting]) {
        expect(chat.messages.where((x) => x.contains(m(e))), isEmpty);
        final r = a.record(eventIdFor(e.id))!;
        expect(r['state'], 'superseded', reason: e.id);
        expect('${r['reason']}', contains('newer execution'));
      }
      expect(chat.messages.where((x) => x.contains(m(delivering))), isEmpty);
      expect(chat.messages.where((x) => x.contains(m(sent))), isEmpty);
      expect(chat.messages.where((x) => x.contains(m(reviewed))), isEmpty);
      expect(a.record(eventIdFor(delivering.id))!['state'], 'uncertain');
      expect(a.record(eventIdFor(reviewed.id))!['state'], 'held');
      // A second restart sends nothing again.
      await a.stop();
      final b = agent();
      await b.start();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await b.stop();
      expect(chat.messages, isEmpty);
    });

    test(
      'status names a stopped agent and the execution nobody handed over',
      () async {
        final e = await h.run('Finished; the agent is not running.');
        await h.completion(e);
        final config = BridgeConfig.fromJson({
          'port': 0,
          'state_dir': h.config.stateDir,
          'auth': {'mode': 'oauth'},
          'claude': {'executable': '/usr/bin/true'},
          'projects': [
            {'id': 'demo', 'name': 'Demo', 'path': h.tp.projectDir},
          ],
          'chatgpt_handoff': {'conversation_url': url},
        });
        final st = await SystemStatus.collect(config, probePublic: false);
        expect(
          st.summary,
          contains('Handoff agent stopped. Automatic reviews unavailable.'),
        );
        final text = st.render();
        expect(
          text,
          contains('Handoff agent stopped. Automatic reviews unavailable'),
        );
        expect(text, contains('${e.id} finished'));
        expect(text, contains('Fix: ./bridge up'));
        expect(text, contains('Autonomous development:'));
        expect(text, contains('Latest finished execution:'));
      },
    );
  });
}

String _crashes(ServiceGuard g) {
  final c = (g.read()['crashes'] as List?) ?? const [];
  return '[${c.map((x) => '"$x"').join(',')}]';
}
