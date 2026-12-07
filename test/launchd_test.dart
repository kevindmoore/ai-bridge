@Tags(['launchd'])
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'launchd_isolation.dart';
import 'support.dart';

/// The background services under the real launchd, fully isolated: own
/// labels (not loaded at login), a temporary state directory and port, a
/// fake tunnel whose URL changes only when it restarts, the fake `claude`
/// and a file outbox instead of Chrome. Opt-in (it compiles the binaries
/// and takes a few minutes): BRIDGE_LAUNCHD_TESTS=1 dart test -t launchd
void main() {
  final enabled = Platform.environment['BRIDGE_LAUNCHD_TESTS'] == '1';
  final repo = Directory.current.path;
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
    bool Function() ok, {
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final end = DateTime.now().add(timeout);
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
      await Future<void>.delayed(const Duration(milliseconds: 500));
    }
  }

  Map<String, Object?> json(String path) => ChatgptHandoffAgent.readJson(path);
  String state() => config.stateDir;
  int? serverPid() => int.tryParse(
    File('${state()}/bridge.pid').existsSync()
        ? File('${state()}/bridge.pid').readAsStringSync().trim()
        : '',
  );
  int? agentPid() =>
      json('${state()}/chatgpt_handoff/agent.json')['pid'] as int?;
  String? url() => File('${state()}/public_url').existsSync()
      ? File('${state()}/public_url').readAsStringSync().trim()
      : null;
  Map<String, Object?> guard(String s) =>
      json(ServiceGuard.statePath(state(), s));
  bool agentRunning() =>
      processAlive(agentPid()) && guard(agentService)['state'] == 'running';
  List<String> sent() => File(outbox).existsSync()
      ? File(outbox).readAsLinesSync().where((l) => l.isNotEmpty).toList()
      : [];
  int processes(String needle) =>
      '${Process.runSync('ps', ['-axo', 'command=']).stdout}'
          .split('\n')
          .where(
            (l) =>
                l.contains(needle) &&
                l.contains(cfg) &&
                !l.contains('bridge_launcher'),
          )
          .length;

  setUpAll(() async {
    if (!enabled) return;
    tmp = Directory.systemTemp.createTempSync('bridge-launchd-');
    tmp = Directory(tmp.resolveSymbolicLinksSync());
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
    final project = TestProject.create();
    final tunnel = File('${tmp.path}/fake_tunnel.sh')
      ..writeAsStringSync(
        '#!/bin/bash\n'
        'echo "INF |  https://fake-\$RANDOM\$RANDOM.trycloudflare.com  |"\n'
        'while true; do sleep 1; done\n',
      );
    Process.runSync('chmod', ['+x', tunnel.path]);
    final rnd = Random();
    cfg = '${tmp.path}/bridge.json';
    File(cfg).writeAsStringSync(
      jsonEncode({
        'port': 20000 + rnd.nextInt(9000),
        'state_dir': '${tmp.path}/state',
        'auth': {'mode': 'oauth'},
        'tunnel': {
          'command': [tunnel.path],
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
              'com.ai-bridge.test${rnd.nextInt(1 << 30)}',
          'start_at_login': false,
        },
      }),
    );
    config = BridgeConfig.load(cfg);
    Directory(config.stateDir).createSync(recursive: true);
    OwnerPassphrase(
      '${config.stateDir}/owner_passphrase.json',
    ).set('launchd test passphrase');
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

  test('1. up from everything stopped', () async {
    final r = await cli(['up']);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(launchd.state(serverService).running, isTrue);
    expect(launchd.state(agentService).running, isTrue);
    // The job's program is the server's stable launcher; the server is
    // its child.
    expect(launchd.state(serverService).pid, parentPid(serverPid()!));
    expect(ownedByJob(launchd.state(serverService), serverPid()), isTrue);
    expect(url(), startsWith('https://fake-'));
    await until('agent running', agentRunning);
    expect((guard(agentService)['checks'] as Map)['channel'], 'test outbox');
    expect('${r.stdout}', contains('Handoff agent running.'));
    final st = await cli(['status', '--quick']);
    expect(st.exitCode, 0, reason: '${st.stdout}');
    expect('${st.stdout}', contains('background service'));
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('2. up when everything already runs changes nothing', () async {
    final s = serverPid();
    final a = agentPid();
    final r = await cli(['up']);
    expect(r.exitCode, 0);
    expect('${r.stdout}', contains('Bridge server: already running'));
    expect('${r.stdout}', contains('Handoff agent: already running'));
    expect(serverPid(), s);
    expect(agentPid(), a);
    expect(processes('bridge_server serve'), 1);
    expect(processes('chatgpt_handoff agent'), 1);
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('3. up when only the server runs starts just the agent', () async {
    Process.runSync('launchctl', ['bootout', launchd.target(agentService)]);
    await until('agent gone', () => !processAlive(agentPid()));
    final s = serverPid();
    final st = await cli(['status', '--quick']);
    expect(
      '${st.stdout}',
      contains('Handoff agent stopped. Automatic reviews unavailable.'),
    );
    final r = await cli(['up']);
    expect(r.exitCode, 0, reason: '${r.stdout}');
    expect(serverPid(), s);
    await until('agent running', agentRunning);
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('4. up when only an agent runs (terminal) starts the server; the '
      'service agent waits and takes over without duplicates', () async {
    expect((await cli(['down'])).exitCode, 0);
    expect(launchd.state(serverService).loaded, isFalse);
    final terminal = await Process.start('$bin/chatgpt_handoff', [
      'agent',
      '--config',
      cfg,
    ], environment: env);
    terminal.stdout.drain<void>();
    terminal.stderr.drain<void>();
    await until('terminal agent', () => agentPid() == terminal.pid);
    final r = await cli(['up']);
    expect(r.exitCode, 0, reason: '${r.stdout}');
    expect(launchd.state(serverService).running, isTrue);
    await until(
      'service agent on standby',
      () => guard(agentService)['state'] == 'standby',
    );
    expect(agentPid(), terminal.pid, reason: 'one agent owns the loop');
    terminal.kill(ProcessSignal.sigterm);
    await terminal.exitCode;
    await until(
      'service agent takes over',
      () => agentRunning() && agentPid() != terminal.pid,
      timeout: const Duration(seconds: 40),
    );
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('5. restart keeps the tunnel URL', () async {
    final u = url();
    final tunnel = await TunnelManager.runningPid(config);
    final s = serverPid();
    final r = await cli(['restart']);
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    expect(serverPid(), isNot(s));
    expect(url(), u);
    expect(await TunnelManager.runningPid(config), tunnel);
    await until('agent running', agentRunning);
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('6. an agent crash is recorded and recovered', () async {
    final a = agentPid()!;
    Process.killPid(a, ProcessSignal.sigkill);
    await until(
      'agent back',
      () => agentRunning() && agentPid() != a,
      timeout: const Duration(seconds: 60),
    );
    expect(guard(agentService)['crashes'], hasLength(1));
    expect(
      File('${state()}/logs/services.log').readAsStringSync(),
      contains('handoff-agent  previous run (pid'),
    );
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('7. a server crash is recorded and recovered; URL kept', () async {
    final s = serverPid()!;
    final u = url();
    Process.killPid(s, ProcessSignal.sigkill);
    await until(
      'server back',
      () => processAlive(serverPid()) && serverPid() != s,
      timeout: const Duration(seconds: 60),
    );
    await until(
      'server healthy',
      () => guard(serverService)['state'] == 'running',
    );
    expect(guard(serverService)['crashes'], hasLength(1));
    expect(url(), u, reason: 'the tunnel survives a server crash');
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test('8. a completion while the agent is down is handed over once after '
      'recovery', () async {
    Process.runSync('launchctl', ['bootout', launchd.target(agentService)]);
    await until('agent gone', () => !processAlive(agentPid()));
    final before = sent().length;
    final r = await cli([
      'submit',
      '--project',
      'demo',
    ], stdinText: 'Routine work finished while the agent was down.');
    expect(r.exitCode, 0, reason: '${r.stdout}${r.stderr}');
    final exec = RegExp(r'exec_\w+').firstMatch('${r.stdout}')![0]!;
    await until(
      'completion event',
      () => File('${state()}/completion_events/evt-$exec.json').existsSync(),
    );
    expect(sent().length, before, reason: 'nobody delivered it yet');
    expect((await cli(['up'])).exitCode, 0);
    await until('handoff delivered', () => sent().any((m) => m.contains(exec)));
    expect((await cli(['restart'])).exitCode, 0);
    await until('agent running', agentRunning);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(sent().where((m) => m.contains(exec)), hasLength(1));
  }, skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1');

  test(
    '9. down stops both and keeps a running Claude task; up re-adopts it',
    () async {
      final r = await cli([
        'submit',
        '--project',
        'demo',
      ], stdinText: 'A long task that survives down. MODE=sleep please.');
      final exec = RegExp(r'exec_\w+').firstMatch('${r.stdout}')![0]!;
      String execState() =>
          '${json('${state()}/executions/$exec/meta.json')['state']}';
      await until('task running', () => execState() == 'running');
      final d = await cli(['down']);
      expect(d.exitCode, 0);
      expect('${d.stdout}', contains('Claude Code keeps running $exec'));
      expect(launchd.state(serverService).loaded, isFalse);
      expect(launchd.state(agentService).loaded, isFalse);
      expect(processAlive(serverPid()), isFalse);
      expect(execState(), 'running');
      final st = await cli(['status', '--quick']);
      expect(st.exitCode, 1);
      expect('${st.stdout}', startsWith('Bridge stopped.'));
      expect((await cli(['up'])).exitCode, 0);
      final again = await cli(['status', '--quick']);
      expect('${again.stdout}', contains(exec));
      expect(execState(), 'running');
    },
    skip: enabled ? false : 'set BRIDGE_LAUNCHD_TESTS=1',
  );
}
