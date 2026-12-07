@Tags(['launchd'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'launchd_isolation.dart';
import 'support.dart';

/// The VPS relay under the real launchd services, isolated: a local,
/// unprivileged OpenSSH server stands in for the VPS (with the generated
/// key restrictions), own labels, temporary state and ports, fake
/// `claude`, a file outbox instead of Chrome, no Cloudflare tunnel.
/// Opt-in: BRIDGE_LAUNCHD_TESTS=1 dart test -t launchd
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
  late Map<String, String> env;
  late int sshPort;
  late int remotePort;
  late Process sshd;

  Future<ProcessResult> cli(List<String> args) async {
    final p = await Process.start('$bin/bridge_server', [
      ...args,
      '--config',
      cfg,
    ], environment: env);
    await p.stdin.close();
    final out = await p.stdout.transform(utf8.decoder).join();
    final err = await p.stderr.transform(utf8.decoder).join();
    return ProcessResult(p.pid, await p.exitCode, out, err);
  }

  Future<void> until(
    String what,
    Future<bool> Function() ok, {
    int seconds = 90,
  }) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!await ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Map<String, Object?> relay() =>
      ChatgptHandoffAgent.readJson(RelayManager.statePath(config.stateDir));
  int count(String needle) =>
      '${Process.runSync('ps', ['-axo', 'command=']).stdout}'
          .split('\n')
          .where((l) => l.contains(needle) && !l.contains('bridge_launcher'))
          .length;
  int sshCount() => count('127.0.0.1:$remotePort:127.0.0.1:');
  Future<(int?, String)> viaVps(String path) async {
    final c = HttpClient();
    try {
      final q = await c.getUrl(Uri.parse('http://127.0.0.1:$remotePort$path'));
      q.headers
        ..set('Host', host)
        ..set('X-Forwarded-For', '203.0.113.9')
        ..set('X-Forwarded-Proto', 'https');
      final r = await q.close();
      return (r.statusCode, await r.transform(utf8.decoder).join());
    } catch (_) {
      return (null, '');
    } finally {
      c.close(force: true);
    }
  }

  setUpAll(() async {
    if (!enabled) return;
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('bridge-relay-ld-')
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
    final rnd = Random();
    sshPort = 31000 + rnd.nextInt(8000);
    remotePort = 41000 + rnd.nextInt(8000);
    final port = 20000 + rnd.nextInt(9000);
    for (final k in ['host_key', 'relay_key']) {
      Process.runSync('ssh-keygen', [
        '-q',
        '-t',
        'ed25519',
        '-N',
        '',
        '-f',
        '${tmp.path}/$k',
      ]);
    }
    final settings = RelaySettings.parse({
      'mode': 'ssh_vps',
      'hostname': host,
      'ssh_host': '127.0.0.1',
      'remote_port': remotePort,
    }, port: port);
    File('${tmp.path}/authorized_keys').writeAsStringSync(
      '${authorizedKey(settings, File('${tmp.path}/relay_key.pub').readAsStringSync())}\n',
    );
    File('${tmp.path}/sshd_config').writeAsStringSync('''
Port $sshPort
ListenAddress 127.0.0.1
HostKey ${tmp.path}/host_key
AuthorizedKeysFile ${tmp.path}/authorized_keys
PasswordAuthentication no
KbdInteractiveAuthentication no
UsePAM no
StrictModes no
PidFile ${tmp.path}/sshd.pid
AllowTcpForwarding remote
GatewayPorts no
ClientAliveInterval 5
ClientAliveCountMax 2
''');
    File('${tmp.path}/known_hosts').writeAsStringSync(
      '[127.0.0.1]:$sshPort ${File('${tmp.path}/host_key.pub').readAsStringSync().trim()}\n',
    );
    sshd = await Process.start('/usr/sbin/sshd', [
      '-D',
      '-f',
      '${tmp.path}/sshd_config',
      '-E',
      '${tmp.path}/sshd.log',
    ]);
    final project = TestProject.create();
    cfg = '${tmp.path}/bridge.json';
    File(cfg).writeAsStringSync(
      jsonEncode({
        'port': port,
        'state_dir': '${tmp.path}/state',
        'auth': {'mode': 'oauth'},
        'relay': {
          'mode': 'ssh_vps',
          'hostname': host,
          'ssh_host': '127.0.0.1',
          'ssh_port': sshPort,
          'ssh_user': Platform.environment['USER'],
          'identity_file': '${tmp.path}/relay_key',
          'known_hosts': '${tmp.path}/known_hosts',
          'remote_port': remotePort,
          'local_port': port + 1,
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
              'com.ai-bridge.rtest${rnd.nextInt(1 << 30)}',
          'start_at_login': false,
        },
      }),
    );
    config = BridgeConfig.load(cfg);
    Directory(config.stateDir).createSync(recursive: true);
    OwnerPassphrase(
      '${config.stateDir}/owner_passphrase.json',
    ).set('relay launchd test passphrase');
    ChatgptHandoffAgent.enable(
      config.stateDir,
      HandoffSettings.fromJson(config.chatgptHandoff)!,
      by: 'test',
    );
    env = isolatedServiceEnv(tmp, {'CHATGPT_HANDOFF_TEST_OUTBOX': '${tmp.path}/outbox.txt'});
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
    for (final s in serviceNames) {
      Process.runSync('launchctl', ['bootout', launchd.target(s)]);
      Process.runSync('launchctl', ['enable', launchd.target(s)]);
    }
    final p = await RelayManager.runningPid(config);
    if (p != null) Process.killPid(p, ProcessSignal.sigkill);
    Process.runSync('pkill', ['-KILL', '-P', '${sshd.pid}']);
    sshd.kill(ProcessSignal.sigkill);
    tmp.deleteSync(recursive: true);
  });

  test(
    'up starts server, relay and agent; the relay serves the hostname',
    () async {
      final r = await cli(['up']);
      expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
      await until(
        'relay established',
        () async => relay()['state'] == 'established',
      );
      final h = await viaVps('/healthz');
      expect(h.$1, 200);
      expect(jsonDecode(h.$2)['via'], 'relay');
      final st = await cli(['status', '--quick']);
      expect('${st.stdout}', contains('https://$host/mcp via SSH'));
      expect('${st.stdout}', contains('connected'));
      expect(sshCount(), 1);
      expect(count('bridge_server serve --config $cfg'), 1);
    },
    skip: skip,
  );

  test(
    'restart keeps the same SSH relay (no reconnect, same hostname)',
    () async {
      final pid = await RelayManager.runningPid(config);
      expect((await cli(['restart'])).exitCode, 0);
      expect(await RelayManager.runningPid(config), pid);
      expect((await viaVps('/healthz')).$1, 200);
      expect(sshCount(), 1);
    },
    skip: skip,
  );

  test('an SSH disconnect is recovered automatically', () async {
    final pid = (await RelayManager.runningPid(config))!;
    Process.killPid(pid, ProcessSignal.sigkill);
    await until('reconnected', () async {
      final p = await RelayManager.runningPid(config);
      return p != null && p != pid && relay()['state'] == 'established';
    });
    expect((await viaVps('/healthz')).$1, 200);
    expect(sshCount(), 1);
  }, skip: skip);

  test(
    'Mac restart simulation (down, then up): relay back, nothing duplicated',
    () async {
      expect((await cli(['down'])).exitCode, 0);
      await until('relay closed', () async => sshCount() == 0);
      expect((await viaVps('/healthz')).$1, isNull, reason: 'VPS port freed');
      expect((await cli(['up'])).exitCode, 0);
      await until(
        'relay established',
        () async => relay()['state'] == 'established',
      );
      expect((await viaVps('/healthz')).$1, 200);
      expect(sshCount(), 1);
      expect(count('bridge_server serve --config $cfg'), 1);
      expect(count('chatgpt_handoff agent --config $cfg'), 1);
      expect(
        File('${config.stateDir}/logs/server.log').readAsStringSync(),
        isNot(contains('Unhandled exception')),
      );
      final logs = [
        for (final f in Directory(
          config.stateDir,
        ).listSync(recursive: true).whereType<File>())
          if (f.path.endsWith('.log')) f.readAsStringSync(),
      ].join();
      expect(logs, isNot(contains('PRIVATE KEY')));
    },
    skip: skip,
  );
}
