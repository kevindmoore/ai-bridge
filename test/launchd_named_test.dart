@Tags(['launchd'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'launchd_isolation.dart';
import 'support.dart';

/// The named (stable hostname) tunnel under the real launchd services,
/// isolated: own labels, temporary state and port, a fake cloudflared
/// (no Cloudflare, no DNS), fake `claude` and a file outbox instead of
/// Chrome. Opt-in: BRIDGE_LAUNCHD_TESTS=1 dart test -t launchd
void main() {
  final enabled = Platform.environment['BRIDGE_LAUNCHD_TESTS'] == '1';
  final skip = enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1';
  final repo = Directory.current.path;
  const host = 'ai-bridge.example.com';
  late Directory tmp;
  late String bin;
  late String cfg;
  late BridgeConfig config;
  late Launchd launchd;
  late String outbox;
  late Map<String, String> env;

  Future<ProcessResult> cli(List<String> args, {String? stdinText}) async {
    final p = await Process.start('$bin/bridge_server', [
      ...args,
      '--config',
      cfg,
    ], environment: env);
    if (stdinText != null) p.stdin.write(stdinText);
    await p.stdin.close();
    final out = await p.stdout.transform(utf8.decoder).join();
    final err = await p.stderr.transform(utf8.decoder).join();
    return ProcessResult(p.pid, await p.exitCode, out, err);
  }

  Future<void> until(
    String what,
    Future<bool> Function() ok, {
    int seconds = 60,
  }) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!await ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  String state() => config.stateDir;
  Map<String, Object?> tunnelState() =>
      ChatgptHandoffAgent.readJson(TunnelManager.statePath(state()));
  int count(String needle) =>
      '${Process.runSync('ps', ['-axo', 'command=']).stdout}'
          .split('\n')
          .where(
            (l) =>
                l.contains(needle) &&
                l.contains(tmp.path) &&
                !l.contains('bridge_launcher'),
          )
          .length;

  setUpAll(() async {
    if (!enabled) return;
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('bridge-named-')
          .resolveSymbolicLinksSync(),
    );
    bin = '${tmp.path}/build';
    Directory(bin).createSync();
    for (final b in ['bridge_server', 'chatgpt_handoff']) {
      final r = await Process.run('dart', [
        'compile',
        'exe',
        '$repo/bin/$b.dart',
        '-o',
        '$bin/$b',
      ]);
      if (r.exitCode != 0) throw StateError('compile $b: ${r.stderr}');
    }
    final r = await Process.run('xcrun', [
      'swiftc',
      '-O',
      '$repo/tool/launcher/bridge_launcher.swift',
      '-o',
      '$bin/bridge_launcher',
    ]);
    if (r.exitCode != 0) throw StateError('launcher: ${r.stderr}');
    File('$bin/bridge_launcher').copySync('$bin/bridge_launcher_server');
    Directory('${tmp.path}/cfbin').createSync();
    // launchd's PATH may not include dart, so the launcher names it exactly.
    final fakeCloudflared = File('${tmp.path}/cfbin/cloudflared')
      ..writeAsStringSync(
        '#!/bin/sh\nexec "${Platform.resolvedExecutable}" '
        '"$repo/test/fixtures/fake_cloudflared.dart" "\$@"\n',
      );
    Process.runSync('chmod', ['+x', fakeCloudflared.path]);
    final creds = File('${tmp.path}/cf/creds.json')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"TunnelSecret":"never-logged"}');
    Process.runSync('chmod', ['600', creds.path]);
    final project = TestProject.create();
    final rnd = Random();
    final port = 20000 + rnd.nextInt(9000);
    cfg = '${tmp.path}/bridge.json';
    File(cfg).writeAsStringSync(
      jsonEncode({
        'port': port,
        'state_dir': '${tmp.path}/state',
        'auth': {'mode': 'oauth'},
        'tunnel': {
          'mode': 'named',
          'named': {
            'hostname': host,
            'tunnel': 'test-tunnel',
            'credentials_file': creds.path,
            'metrics': '127.0.0.1:${port + 1}',
            'cloudflared': '${tmp.path}/cfbin/cloudflared',
          },
        },
        'claude': {'executable': fakeClaudePath},
        'keep_awake_while_running': false,
        'projects': [
          {'id': 'demo', 'name': 'Demo', 'path': project.projectDir},
        ],
        'chatgpt_handoff': {
          'conversation_url':
              'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
        },
        'services': {
          'label_prefix':
              'com.ai-bridge.ntest${rnd.nextInt(1 << 30)}',
          'start_at_login': false,
        },
      }),
    );
    config = BridgeConfig.load(cfg);
    Directory(config.stateDir).createSync(recursive: true);
    OwnerPassphrase(
      '${config.stateDir}/owner_passphrase.json',
    ).set('named tunnel test passphrase');
    ChatgptHandoffAgent.enable(
      config.stateDir,
      HandoffSettings.fromJson(config.chatgptHandoff)!,
      by: 'test',
    );
    outbox = '${tmp.path}/outbox.txt';
    env = isolatedServiceEnv(tmp, {'CHATGPT_HANDOFF_TEST_OUTBOX': outbox});
    launchd = Launchd(
      stateDir: config.stateDir,
      settings: ServiceSettings.fromJson(config.services),
      root: tmp.path,
      configPath: cfg,
      // A private home: even a start-at-login plist can never land in the real ~/Library/LaunchAgents.
      home: '${tmp.path}/home',
    );
    assertServiceIsolation(tmp: tmp.path, launchd: launchd, childEnv: env);
  });

  tearDownAll(() async {
    if (!enabled) return;
    await cli(['down']);
    await cli(['stop', '--stop-tasks']);
    for (final s in serviceNames) {
      Process.runSync('launchctl', ['bootout', launchd.target(s)]);
      Process.runSync('launchctl', ['enable', launchd.target(s)]);
    }
    final t = await TunnelManager.runningPid(config);
    if (t != null) Process.killPid(t, ProcessSignal.sigkill);
    tmp.deleteSync(recursive: true);
  });

  test(
    'up runs server, named tunnel and agent; the hostname is reported',
    () async {
      final r = await cli(['up']);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      await until(
        'tunnel connected',
        () async => tunnelState()['connected'] == true,
      );
      final st = await cli(['status', '--quick']);
      expect(
        '${st.stdout}',
        contains('https://$host/mcp — cloudflared running'),
      );
      expect('${st.stdout}', contains('connected to Cloudflare'));
      expect('${st.stdout}', isNot(contains('trycloudflare')));
      expect(File('${state()}/public_url').existsSync(), isFalse);
      expect(count('bridge_server serve'), 1);
      expect(count('cloudflared tunnel'), 1);
    },
    skip: skip,
  );

  test('restart keeps the tunnel and the hostname', () async {
    final tunnel = await TunnelManager.runningPid(config);
    expect((await cli(['restart'])).exitCode, 0);
    expect(await TunnelManager.runningPid(config), tunnel);
    final st = await cli(['status', '--quick']);
    expect('${st.stdout}', contains('https://$host/mcp'));
    expect(count('cloudflared tunnel'), 1);
  }, skip: skip);

  test(
    'a network outage is reported, recovered, and loses no completion',
    () async {
      final outage = File('${state()}/cloudflared/OUTAGE')
        ..writeAsStringSync('');
      await until(
        'disconnected',
        () async => tunnelState()['connected'] == false,
      );
      final st = await cli(['status', '--quick']);
      expect('${st.stdout}', contains('NOT connected to Cloudflare'));
      expect('${st.stdout}', contains('cloudflared reconnects by itself'));
      // Work continues locally; its completion is handed to ChatGPT once.
      final r = await cli([
        'submit',
        '--project',
        'demo',
      ], stdinText: 'Routine work during a tunnel outage.');
      final exec = RegExp(r'exec_\w+').firstMatch('${r.stdout}')![0]!;
      await until(
        'handoff',
        () async =>
            File(outbox).existsSync() &&
            File(outbox).readAsStringSync().contains(exec),
      );
      outage.deleteSync();
      await until(
        'reconnected',
        () async => tunnelState()['connected'] == true,
      );
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(
        RegExp(exec).allMatches(File(outbox).readAsStringSync()).length,
        greaterThanOrEqualTo(1),
      );
      expect(
        File(
          outbox,
        ).readAsLinesSync().where((l) => l.contains('handoff evt-$exec')),
        hasLength(1),
      );
    },
    skip: skip,
  );

  test(
    'a tunnel process failure is restarted with the same hostname',
    () async {
      final tunnel = (await TunnelManager.runningPid(config))!;
      Process.killPid(tunnel, ProcessSignal.sigkill);
      await until('tunnel restarted', () async {
        final p = await TunnelManager.runningPid(config);
        return p != null && p != tunnel && tunnelState()['connected'] == true;
      });
      expect(tunnelState()['hostname'], host);
      expect(count('cloudflared tunnel'), 1);
    },
    skip: skip,
  );

  test(
    'Mac restart simulation (down, then up as at login): same hostname, no duplicates',
    () async {
      expect((await cli(['down'])).exitCode, 0);
      expect(await TunnelManager.runningPid(config), isNull);
      expect(count('cloudflared tunnel'), 0);
      expect((await cli(['up'])).exitCode, 0);
      await until('connected', () async => tunnelState()['connected'] == true);
      final st = await cli(['status', '--quick']);
      expect(
        '${st.stdout}',
        contains('https://$host/mcp — cloudflared running'),
      );
      expect(count('bridge_server serve'), 1);
      expect(count('chatgpt_handoff agent'), 1);
      expect(count('cloudflared tunnel'), 1);
      final logs = [
        for (final f in Directory(
          state(),
        ).listSync(recursive: true).whereType<File>())
          if (f.path.endsWith('.log')) f.readAsStringSync(),
      ].join();
      expect(
        logs,
        isNot(contains('never-logged')),
        reason: 'credentials never logged',
      );
    },
    skip: skip,
  );
}
