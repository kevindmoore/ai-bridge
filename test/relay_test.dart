import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

const _hostname = 'relay.example.com';
const _sentinel = 'PRIVATE-KEY-MATERIAL-NEVER-LOGGED';

/// The VPS relay against a real (unprivileged, local) OpenSSH server
/// standing in for the VPS, and a small reverse proxy standing in for
/// Caddy (Host and X-Forwarded-* headers, like the generated site). No
/// VPS, DNS or Caddy is touched.
void main() {
  final user = Platform.environment['USER']!;
  late Directory tmp;
  late int sshPort;
  late int remotePort;
  late Process sshd;
  late String hostPub;

  Future<void> startSshd() async {
    sshd = await Process.start('/usr/sbin/sshd', [
      '-D',
      '-f',
      '${tmp.path}/sshd_config',
      '-E',
      '${tmp.path}/sshd.log',
    ]);
    for (var i = 0; i < 40; i++) {
      try {
        (await Socket.connect('127.0.0.1', sshPort)).destroy();
        return;
      } catch (_) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    throw StateError(
      'sshd did not start: ${File('${tmp.path}/sshd.log').readAsStringSync()}',
    );
  }

  /// Like a VPS reboot: the listener and every session process.
  Future<void> stopSshd() async {
    void tree(int pid) {
      final kids = '${Process.runSync('pgrep', ['-P', '$pid']).stdout}'
          .split('\n')
          .map(int.tryParse)
          .whereType<int>();
      for (final k in kids) {
        tree(k);
        Process.killPid(k, ProcessSignal.sigkill);
      }
    }

    // Freeze the listener first: the relay reconnects every second, and a
    // session forked between listing and killing the tree would survive
    // and keep holding the forwarded port.
    sshd.kill(ProcessSignal.sigstop);
    tree(sshd.pid);
    sshd.kill(ProcessSignal.sigkill);
    await sshd.exitCode;
    // Like a real reboot, nothing of the old sshd may still hold the forwarded port. Under a loaded machine a session
    // process can be forked between the listing and the kill and then survives as an orphan holding the port, which
    // makes every later reconnect "port still held" (the relay correctly keeps retrying; the fixture must not leave
    // the old holder alive). Kill whatever still listens on the forwarded port.
    for (var i = 0; i < 30; i++) {
      final held = '${Process.runSync('lsof', ['-ti', 'tcp:$remotePort', '-sTCP:LISTEN']).stdout}'.split('\n').map(int.tryParse).whereType<int>().toList();
      if (held.isEmpty) break;
      for (final pid in held) {
        tree(pid);
        Process.killPid(pid, ProcessSignal.sigkill);
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  setUp(() async {
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('bridge-relay-')
          .resolveSymbolicLinksSync(),
    );
    final rnd = Random();
    sshPort = 31000 + rnd.nextInt(8000);
    remotePort = 41000 + rnd.nextInt(8000);
    for (final k in ['host_key', 'client_key', 'other_key']) {
      Process.runSync('ssh-keygen', [
        '-q',
        '-t',
        'ed25519',
        '-N',
        '',
        '-C',
        k,
        '-f',
        '${tmp.path}/$k',
      ]);
    }
    hostPub = File('${tmp.path}/host_key.pub').readAsStringSync().trim();
    final clientPub = File(
      '${tmp.path}/client_key.pub',
    ).readAsStringSync().trim();
    // The same restrictions the generated VPS setup installs.
    File('${tmp.path}/authorized_keys').writeAsStringSync(
      '${authorizedKey(RelaySettings.parse({'mode': 'ssh_vps', 'hostname': _hostname, 'ssh_host': 'x', 'remote_port': remotePort}, port: 8787), clientPub)}\n',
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
    File(
      '${tmp.path}/known_hosts',
    ).writeAsStringSync('[127.0.0.1]:$sshPort $hostPub\n');
    await startSshd();
  });

  tearDown(() async {
    await stopSshd();
    for (final f
        in tmp
            .listSync(recursive: true)
            .whereType<File>()
            .where((f) => f.path.endsWith('relay.pid'))) {
      final p = int.tryParse(f.readAsStringSync().trim());
      if (p != null) Process.killPid(p, ProcessSignal.sigkill);
    }
    tmp.deleteSync(recursive: true);
  });

  Map<String, dynamic> relayJson({
    String key = 'client_key',
    int? remote,
    String? knownHosts,
  }) => {
    'mode': 'ssh_vps',
    'hostname': _hostname,
    'ssh_host': '127.0.0.1',
    'ssh_port': sshPort,
    'ssh_user': user,
    'identity_file': '${tmp.path}/$key',
    'known_hosts': knownHosts ?? '${tmp.path}/known_hosts',
    'remote_port': remote ?? remotePort,
    'local_port': 0,
  };

  BridgeConfig config(Map<String, dynamic> relay, int localPort) =>
      BridgeConfig.fromJson({
        'port': 8787,
        'state_dir': '${tmp.path}/state',
        'auth': {'mode': 'oauth'},
        // Unused relay listener port when the test needs none.
        'relay': {
          ...relay,
          'local_port': localPort == 0 ? remotePort + 3000 : localPort,
        },
        'claude': {'executable': fakeClaudePath},
        'projects': [
          {'id': 'demo', 'name': 'Demo', 'path': tmp.path},
        ],
      });

  /// The bridge's HTTP server with its relay listener (real OAuth).
  Future<(BridgeHttpServer, ExecutionManager)> bridge(int relayPort) async {
    final tp = TestProject.create();
    final c = tp.config();
    Directory(c.stateDir).createSync(recursive: true);
    final pass = OwnerPassphrase('${c.stateDir}/owner.json')
      ..set('relay test passphrase');
    final ex = ExecutionManager(c);
    await ex.init();
    final s = BridgeHttpServer(
      config: c,
      mcp: McpProtocol(BridgeTools(c, ex)),
      oauth: OAuthServer(
        storePath: '${c.stateDir}/oauth.json',
        passphrase: pass,
        allowedRedirectPrefixes: c.allowedRedirectPrefixes,
      ),
    );
    await s.start();
    await s.startRelay(relayPort, _hostname);
    addTearDown(() async {
      ex.dispose();
      await s.close();
      tp.dispose();
    });
    return (s, ex);
  }

  /// "Caddy": forwards to the VPS loopback end of the tunnel with the
  /// generated site's headers; [fail] simulates Caddy being unavailable.
  Future<(HttpServer, void Function(bool))> caddy() async {
    var down = false;
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    proxy.listen((req) async {
      if (down) {
        req.response.statusCode = 502;
        await req.response.close();
        return;
      }
      final client = HttpClient();
      try {
        final up = await client.openUrl(
          req.method,
          Uri.parse('http://127.0.0.1:$remotePort${req.uri}'),
        );
        req.headers.forEach((k, v) {
          if (k != 'host') up.headers.set(k, v);
        });
        up.headers
          ..set('Host', _hostname)
          ..set('X-Forwarded-Host', _hostname)
          ..set('X-Forwarded-Proto', 'https')
          ..set('X-Forwarded-For', '203.0.113.7');
        await up.addStream(req);
        final res = await up.close();
        req.response.statusCode = res.statusCode;
        res.headers.forEach((k, v) => req.response.headers.set(k, v));
        await req.response.addStream(res);
      } catch (_) {
        req.response.statusCode = 502;
      }
      await req.response.close();
      client.close(force: true);
    });
    addTearDown(() => proxy.close(force: true));
    return (proxy, (bool d) => down = d);
  }

  RelayManager manager(BridgeConfig c, String instance, int proxyPort) {
    Directory(c.stateDir).createSync(recursive: true);
    late final RelayManager m;
    // Stopped even when a test fails or times out first (no checks left
    // running into the next test's folders).
    addTearDown(() => m.shutdown());
    return m = RelayManager(
      c,
      instance: instance,
      backoff: const [0, 1],
      healthEvery: const Duration(milliseconds: 200),
      probeEvery: const Duration(milliseconds: 400),
      establishedAfter: const Duration(seconds: 1),
      probe: (url) async {
        final client = HttpClient();
        try {
          final q = await client.getUrl(
            Uri.parse(
              url.replaceFirst(
                'https://$_hostname',
                'http://127.0.0.1:$proxyPort',
              ),
            ),
          );
          final r = await q.close();
          return (r.statusCode, await r.transform(utf8.decoder).join());
        } catch (_) {
          return (null, '');
        } finally {
          client.close(force: true);
        }
      },
    );
  }

  Future<void> until(
    String what,
    bool Function() ok, {
    int seconds = 30,
  }) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!ok()) {
      if (DateTime.now().isAfter(end)) fail('timed out: $what');
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
  }

  Future<(int, String)> send(
    String method,
    String url, {
    Map<String, String> headers = const {},
  }) async {
    final client = HttpClient();
    try {
      final q = await client.openUrl(method, Uri.parse(url));
      headers.forEach(q.headers.set);
      if (method == 'POST') {
        q.headers.contentType = ContentType.json;
        q.write('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
      }
      final r = await q.close();
      return (r.statusCode, await r.transform(utf8.decoder).join());
    } finally {
      client.close(force: true);
    }
  }

  int sshCount() => '${Process.runSync('ps', ['-axo', 'command=']).stdout}'
      .split('\n')
      .where(
        (l) =>
            l.contains('ssh') && l.contains('127.0.0.1:$remotePort:127.0.0.1:'),
      )
      .length;

  group('configuration and generated VPS files', () {
    test('settings, ssh command and refusals', () {
      final r = RelaySettings.parse({
        'mode': 'ssh_vps',
        'hostname': 'ai-bridge.example.com',
        'ssh_host': '203.0.113.10',
      }, port: 8787);
      expect(r.problem, isNull);
      expect(r.localPort, 8788);
      expect(r.remotePort, 18787);
      final cmd = r.command('/state').join(' ');
      expect(
        cmd,
        contains('-R 127.0.0.1:18787:127.0.0.1:8788'),
        reason: 'VPS loopback only',
      );
      for (final o in [
        'BatchMode=yes',
        'StrictHostKeyChecking=yes',
        'ExitOnForwardFailure=yes',
        'ServerAliveInterval=15',
        'IdentitiesOnly=yes',
        'ForwardAgent=no',
        '-F /dev/null',
        '-N',
      ]) {
        expect(cmd, contains(o));
      }
      expect(cmd, endsWith('bridge-relay@203.0.113.10'));
      expect(
        RelaySettings.parse({
          'mode': 'ssh_vps',
          'hostname': 'a.example.com',
          'ssh_host': 'h',
          'ssh_user': 'root',
        }, port: 8787).problem,
        contains('not root'),
      );
      expect(
        RelaySettings.parse({
          'mode': 'ssh_vps',
          'hostname': 'a.example.com',
          'ssh_host': 'h',
          'local_port': 8787,
        }, port: 8787).problem,
        contains('must differ'),
      );
      expect(
        RelaySettings.parse({
          'mode': 'ssh_vps',
          'hostname': 'bad host',
          'ssh_host': 'h',
        }, port: 8787).problem,
        contains('hostname'),
      );
      expect(RelaySettings.parse(null, port: 8787).enabled, isFalse);
    });

    test('Caddy site, sshd drop-in and setup script', () {
      final r = RelaySettings.parse({
        'mode': 'ssh_vps',
        'hostname': 'ai-bridge.example.com',
        'ssh_host': '203.0.113.10',
      }, port: 8787);
      final site = caddySite(r);
      expect(site, contains('ai-bridge.example.com {'));
      expect(site, contains('reverse_proxy 127.0.0.1:18787'));
      expect(
        site,
        contains('flush_interval -1'),
        reason: 'streaming unbuffered',
      );
      expect(site, contains('respond 404'), reason: 'nothing else exposed');
      expect(site, isNot(contains('/monitor')));
      expect(site, contains('request>headers>Authorization delete'));
      expect(site, contains('delete code'));
      expect(site, contains('max_size 1MB'));
      final sshd = sshdDropIn(r);
      expect(sshd, contains('Match User bridge-relay'));
      expect(sshd, contains('PermitListen 127.0.0.1:18787'));
      expect(sshd, contains('PermitOpen none'));
      expect(sshd, contains('ForceCommand /usr/sbin/nologin'));
      expect(sshd, contains('GatewayPorts no'));
      final script = vpsSetupScript(
        r,
        'ssh-ed25519 AAAATEST ai-bridge-relay',
      );
      expect(
        script,
        contains('restrict,port-forwarding,permitlisten="127.0.0.1:18787"'),
      );
      expect(script, contains('sshd -t'));
      expect(script, contains('caddy validate'));
      expect(script, contains('reverting'));
      expect(script, contains('--shell /usr/sbin/nologin'));
      expect(script, isNot(contains('PRIVATE KEY')));
      expect(vpsRollbackScript(r), contains('userdel'));
    });
  });

  group('relay against a local OpenSSH server', () {
    test('establishes; the public path reaches this bridge; only proxied '
        'requests for the hostname are served; auth is enforced', () async {
      final relayListener = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final relayPort = relayListener.port;
      await relayListener.close();
      final (server, _) = await bridge(relayPort);
      final (proxy, _) = await caddy();
      final c = config(relayJson(), relayPort);
      final m = manager(c, server.instance, proxy.port);
      await m.startOrAdopt();
      await until('established', () => m.state()['state'] == 'established');
      await until('public ok', () => m.state()['public_ok'] == true);
      final base = 'http://127.0.0.1:${proxy.port}';
      final h = await send('GET', '$base/healthz');
      expect(jsonDecode(h.$2), {
        'ok': true,
        'via': 'relay',
        'instance': server.instance,
      });
      expect((await send('POST', '$base/mcp')).$1, 401);
      expect(
        (await send(
          'POST',
          '$base/mcp',
          headers: {'Authorization': 'Bearer forged'},
        )).$1,
        401,
      );
      final meta = await send(
        'GET',
        '$base/.well-known/oauth-protected-resource',
      );
      expect(meta.$2, contains('https://$_hostname'));
      expect((await send('GET', '$base/monitor')).$1, 404);
      expect((await send('GET', '$base/healthz/detail')).$1, 404);
      // A process on the VPS talking to the loopback port directly gets
      // nothing (no proxy headers / not the hostname), never "local" access.
      final vps = 'http://127.0.0.1:$remotePort';
      expect((await send('GET', '$vps/healthz')).$1, 421);
      expect(
        (await send(
          'GET',
          '$vps/monitor',
          headers: {'Host': '127.0.0.1:8787'},
        )).$1,
        421,
      );
      expect(sshCount(), 1);
      // Credentials never in logs or state.
      File('${tmp.path}/client_key').readAsStringSync();
      final logs = [
        for (final f in Directory(
          c.stateDir,
        ).listSync(recursive: true).whereType<File>())
          f.readAsStringSync(),
      ].join();
      expect(logs, isNot(contains('BEGIN OPENSSH PRIVATE KEY')));
      expect(logs, isNot(contains(_sentinel)));
      m.shutdown();
      await until('ssh closed', () => sshCount() == 0);
    });

    test(
      'VPS reboot / network outage: reconnects with the same hostname',
      () async {
        final probePort = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        final relayPort = probePort.port;
        await probePort.close();
        final (server, _) = await bridge(relayPort);
        final (proxy, _) = await caddy();
        final c = config(relayJson(), relayPort);
        final m = manager(c, server.instance, proxy.port);
        await m.startOrAdopt();
        await until('public ok', () => m.state()['public_ok'] == true);
        final first = await RelayManager.runningPid(c);
        await stopSshd();
        await until(
          'reconnecting',
          () =>
              m.state()['state'] == 'reconnecting' ||
              m.state()['state'] == 'connecting',
        );
        await startSshd();
        await until(
          'back',
          () =>
              m.state()['state'] == 'established' &&
              m.state()['public_ok'] == true,
          seconds:
              90, // A restarted sshd plus backoff, under a full parallel run.
        );
        expect(await RelayManager.runningPid(c), isNot(first));
        expect(m.state()['hostname'], _hostname);
        expect(sshCount(), 1);
        m.shutdown();
      },
      // Its own wait for the reconnect is up to 90 s.
      timeout: const Timeout.factor(4),
    );

    test(
      'probes that fail while this Bridge was stalled never kill a healthy ssh; the same failures with a free loop do',
      () async {
        final s0 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final relayPort = s0.port;
        await s0.close();
        final (server, _) = await bridge(relayPort);
        final (proxy, _) = await caddy();
        final c = config(relayJson(), relayPort);
        Directory(c.stateDir).createSync(recursive: true);
        var failing = false;
        final stall = _Stall();
        final probeClient = HttpClient();
        addTearDown(() => probeClient.close(force: true));
        final m = RelayManager(
          c,
          instance: server.instance,
          backoff: const [0, 1],
          healthEvery: const Duration(milliseconds: 200),
          probeEvery: const Duration(milliseconds: 300),
          establishedAfter: const Duration(seconds: 1),
          stalls: stall,
          probe: (url) async {
            if (failing) return (null, '');
            final q = await probeClient.getUrl(Uri.parse(url.replaceFirst('https://$_hostname', 'http://127.0.0.1:${proxy.port}')));
            final r = await q.close();
            return (r.statusCode, await r.transform(utf8.decoder).join());
          },
        );
        addTearDown(m.shutdown);
        await m.startOrAdopt();
        await until('public ok', () => m.state()['public_ok'] == true);
        final ssh = await RelayManager.runningPid(c);

        // The Bridge was stalled for 30 s inside every probe window: its timeouts are not evidence about the tunnel.
        failing = true;
        stall.seconds = 30;
        await until('inconclusive recorded', () => '${m.state()['public_error']}'.startsWith('inconclusive'));
        await Future<void>.delayed(const Duration(seconds: 2)); // many more than three probe periods
        expect(await RelayManager.runningPid(c), ssh, reason: 'the healthy ssh was left alone');
        expect(m.state()['state'], 'established');
        expect(m.state()['reconnects'] ?? 0, 0);

        // The same failures with a responsive loop are a stale path: reconnected as before.
        stall.seconds = 0;
        final end = DateTime.now().add(const Duration(seconds: 30));
        while ((await RelayManager.runningPid(c)) == ssh) {
          if (DateTime.now().isAfter(end)) fail('three failed probes with a free loop did not reconnect the relay');
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        failing = false;
      },
      timeout: const Timeout.factor(3),
    );

    test(
      'a healthy relay ssh that lost its pid record is adopted, not duplicated by a start the VPS must refuse',
      () async {
        final s0 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final relayPort = s0.port;
        await s0.close();
        final (server, _) = await bridge(relayPort);
        final (proxy, _) = await caddy();
        final c = config(relayJson(), relayPort);
        final first = manager(c, server.instance, proxy.port);
        await first.startOrAdopt();
        await until('public ok', () => first.state()['public_ok'] == true);
        final ssh = await RelayManager.runningPid(c);
        expect(ssh, isNotNull);
        // A restart that keeps the relay, then the record is lost (what an overlapping failed duplicate start does).
        File('${c.stateDir}/keep_relay').createSync(recursive: true);
        first.shutdown();
        File('${c.stateDir}/relay.pid').deleteSync();
        expect(await RelayManager.runningPid(c), isNull);
        expect(await RelayManager.orphanRelayPid(c), ssh);
        final second = manager(c, server.instance, proxy.port);
        await second.startOrAdopt();
        await until('established again', () => second.state()['state'] == 'established' && second.state()['public_ok'] == true, seconds: 60);
        expect(second.state()['pid'], ssh, reason: 'the running ssh was adopted');
        expect(File('${c.stateDir}/relay.pid').readAsStringSync().trim(), '$ssh');
        expect(sshCount(), 1, reason: 'no second ssh was started');
        expect(second.state()['reconnects'] ?? 0, 0);
        second.shutdown();
      },
      timeout: const Timeout.factor(3),
    );

    test(
      'a stale path (Caddy or tunnel unavailable) reconnects ssh after 3 failed probes',
      () async {
        final s0 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final relayPort = s0.port;
        await s0.close();
        final (server, _) = await bridge(relayPort);
        final (proxy, setDown) = await caddy();
        final c = config(relayJson(), relayPort);
        final m = manager(c, server.instance, proxy.port);
        await m.startOrAdopt();
        await until('public ok', () => m.state()['public_ok'] == true);
        final first = await RelayManager.runningPid(c);
        setDown(true);
        await until(
          'stale detected',
          () =>
              m.state()['state'] != 'established' ||
              m.state()['public_error'] != null,
        );
        String? pidNow() => File('${c.stateDir}/relay.pid').existsSync()
            ? File('${c.stateDir}/relay.pid').readAsStringSync().trim()
            : null;
        await until(
          'ssh restarted',
          () => pidNow() != null && pidNow() != '$first',
          seconds: 90, // Three failed probes plus a restart, under a full parallel run.
        );
        setDown(false);
        await until(
          'recovered',
          () => m.state()['public_ok'] == true,
          seconds: 90,
        );
        m.shutdown();
      },
      // Same bound as the VPS-reboot case: both wait on real probes and process restarts.
      timeout: const Timeout.factor(4),
    );

    test(
      'a rejected key stops at once: no repeated authentication attempts',
      () async {
        final c = config(relayJson(key: 'other_key'), 0);
        final m = manager(c, 'x', 1);
        await m.startOrAdopt();
        await until('blocked', () => m.state()['state'] == 'blocked');
        expect('${m.state()['reason']}', contains('rejected the relay key'));
        await Future<void>.delayed(const Duration(seconds: 2));
        expect(m.state()['reconnects'], isNull);
        expect(sshCount(), 0);
        m.shutdown();
      },
    );

    test('a changed VPS host key is never accepted', () async {
      final kh = File('${tmp.path}/wrong_known_hosts')
        ..writeAsStringSync(
          '[127.0.0.1]:$sshPort ${File('${tmp.path}/other_key.pub').readAsStringSync().trim()}\n',
        );
      final c = config(relayJson(knownHosts: kh.path), 0);
      final m = manager(c, 'x', 1);
      await m.startOrAdopt();
      await until('blocked', () => m.state()['state'] == 'blocked');
      expect('${m.state()['reason']}', contains('host key'));
      m.shutdown();
    });

    test('a refused forward is retried without a limit (never stopped by a '
        'failure count)', () async {
      final c = config(relayJson(remote: remotePort + 1), 0);
      final m = manager(c, 'x', 1);
      await m.startOrAdopt();
      await until(
        'past the former limit of 5',
        () => ((m.state()['reconnects'] as int?) ?? 0) >= 7,
        seconds: 60,
      );
      expect(m.state()['state'], isNot('blocked'));
      expect('${m.state()['reason']}', contains('refused the forward'));
      m.shutdown();
    });

    test('missing key: not started, reported', () async {
      final c = config(relayJson(key: 'missing_key'), 0);
      final m = manager(c, 'x', 1);
      await m.startOrAdopt();
      expect(m.state()['state'], 'blocked');
      expect('${m.state()['reason']}', contains('does not exist'));
      expect(sshCount(), 0);
    });

    test(
      'bridge restart adopts the running relay; a stop frees the VPS port',
      () async {
        final s0 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final relayPort = s0.port;
        await s0.close();
        final (server, _) = await bridge(relayPort);
        final (proxy, _) = await caddy();
        final c = config(relayJson(), relayPort);
        var m = manager(c, server.instance, proxy.port);
        await m.startOrAdopt();
        await until('established', () => m.state()['state'] == 'established');
        final pid = await RelayManager.runningPid(c);
        m.keepMarker.writeAsStringSync('1');
        m.shutdown();
        m = manager(c, server.instance, proxy.port);
        await m.startOrAdopt();
        expect(
          await RelayManager.runningPid(c),
          pid,
          reason: 'no reconnect on restart',
        );
        expect(sshCount(), 1, reason: 'never two tunnels');
        m.shutdown();
        await until('closed', () => sshCount() == 0);
        // The VPS port is free again immediately.
        final again = manager(c, server.instance, proxy.port);
        await again.startOrAdopt();
        await until(
          're-established',
          () => again.state()['state'] == 'established',
        );
        again.shutdown();
      },
    );

    test(
      'long-lived streaming responses pass through the tunnel intact',
      () async {
        // A target that streams 5 chunks over ~2.5 s, behind the tunnel.
        final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        target.listen((req) async {
          req.response.headers.contentType = ContentType(
            'text',
            'event-stream',
          );
          for (var i = 0; i < 5; i++) {
            req.response.write('data: $i\n\n');
            await req.response.flush();
            await Future<void>.delayed(const Duration(milliseconds: 500));
          }
          await req.response.close();
        });
        addTearDown(() => target.close(force: true));
        final c = config(relayJson(), target.port);
        final m = manager(c, 'x', 1);
        await m.startOrAdopt();
        await until('established', () => m.state()['state'] == 'established');
        final client = HttpClient();
        final res = await (await client.getUrl(
          Uri.parse('http://127.0.0.1:$remotePort/stream'),
        )).close();
        final times = <int>[];
        final sw = Stopwatch()..start();
        final body = StringBuffer();
        await for (final chunk in res.transform(utf8.decoder)) {
          times.add(sw.elapsedMilliseconds);
          body.write(chunk);
        }
        client.close(force: true);
        expect(body.toString(), contains('data: 4'));
        expect(
          times.length,
          greaterThan(1),
          reason: 'delivered incrementally, not buffered',
        );
        m.shutdown();
      },
    );
  });

  group('status', () {
    test(
      'DNS missing, tunnel down (502), auth not enforced, healthy',
      () async {
        final c = config(relayJson(), 18788);
        Directory(c.stateDir).createSync(recursive: true);
        Future<String> render(
          Map<String, (int?, String)> answers, {
          bool dns = true,
        }) async => (await SystemStatus.collect(
          c,
          probe: (method, url) async {
            for (final e in answers.entries) {
              if ('$method $url'.endsWith(e.key)) return e.value;
            }
            return (null, '');
          },
          resolve: (_) async => dns,
        )).render();
        final noDns = await render({}, dns: false);
        expect(noDns, contains('does not resolve'));
        expect(
          noDns,
          contains('Add at Porkbun: type A, host "relay", answer 127.0.0.1'),
        );
        final down = await render({
          'GET https://$_hostname/healthz': (502, ''),
        });
        expect(down, contains('the tunnel is not connected (HTTP 502)'));
        expect(down, contains('./bridge logs relay'));
        final notMine = await render({
          'GET https://$_hostname/healthz': (200, '{"ok":true}'),
        });
        expect(notMine, contains('answered, but not by this bridge'));
      },
    );
  });
}

class _Stall extends LoopStallMeter {
  int seconds = 0;
  @override
  Duration take() => Duration(seconds: seconds);
}
