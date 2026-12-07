import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

final _fake = File('test/fixtures/fake_cloudflared.dart').absolute.path;
const _secret = 'TunnelSecret-DO-NOT-LOG-1234567890';

/// Named (stable hostname) and quick tunnels with a fake cloudflared: no
/// Cloudflare account, DNS or network is touched.
void main() {
  late Directory tmp;
  late String bin;
  late String creds;
  late int metricsPort;

  setUp(() {
    tmp = Directory(
      Directory.systemTemp
          .createTempSync('bridge-tunnel-')
          .resolveSymbolicLinksSync(),
    );
    // Named "cloudflared" so the bridge recognises the process.
    bin = '${tmp.path}/bin';
    Directory(bin).createSync();
    Link('$bin/cloudflared').createSync(_fake);
    creds = '${tmp.path}/cf/11111111-2222-3333-4444-555555555555.json';
    File(creds)
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('{"AccountTag":"x","TunnelSecret":"$_secret"}');
    Process.runSync('chmod', ['600', creds]);
    metricsPort = 30000 + Random().nextInt(20000);
  });
  tearDown(() {
    for (final f in ['tunnel.pid', 'tunnel_legacy.pid']) {
      final p = File('${tmp.path}/state/$f');
      if (p.existsSync()) {
        Process.killPid(
          int.parse(p.readAsStringSync().trim()),
          ProcessSignal.sigkill,
        );
      }
    }
    tmp.deleteSync(recursive: true);
  });

  Map<String, dynamic> named({
    String host = 'ai-bridge.example.com',
    String? credentials,
  }) => {
    'mode': 'named',
    'named': {
      'hostname': host,
      'tunnel': '11111111-2222-3333-4444-555555555555',
      'credentials_file': credentials ?? creds,
      'metrics': '127.0.0.1:$metricsPort',
      'cloudflared': '$bin/cloudflared',
    },
  };

  BridgeConfig config(Map<String, dynamic>? tunnel) => BridgeConfig.fromJson({
    'port': 8787,
    'state_dir': '${tmp.path}/state',
    'auth': {'mode': 'oauth'},
    'tunnel': ?tunnel,
    'claude': {'executable': fakeClaudePath},
    'projects': [
      {'id': 'demo', 'name': 'Demo', 'path': tmp.path},
    ],
    'chatgpt_handoff': {
      'conversation_url':
          'https://chatgpt.com/c/6ada2f08-22c0-83e9-81ba-24a2b1285d15',
    },
  });

  TunnelManager manager(BridgeConfig c) {
    Directory(c.stateDir).createSync(recursive: true);
    return TunnelManager(
      c,
      backoff: const [0],
      healthEvery: const Duration(milliseconds: 300),
    );
  }

  Future<void> until(String what, Future<bool> Function() ok) async {
    for (var i = 0; i < 60; i++) {
      if (await ok()) return;
      await Future<void>.delayed(const Duration(milliseconds: 250));
    }
    fail('timed out: $what');
  }

  Map<String, Object?> state(BridgeConfig c) =>
      ChatgptHandoffAgent.readJson(TunnelManager.statePath(c.stateDir));

  group('configuration', () {
    test('1. named tunnel settings and command', () {
      final c = config(named());
      expect(c.tunnel.mode, TunnelMode.named);
      expect(c.tunnel.problem, isNull);
      expect(c.tunnel.stableUrl, 'https://ai-bridge.example.com');
      expect(c.tunnelCommand, [
        '$bin/cloudflared',
        'tunnel',
        '--no-autoupdate',
        '--metrics',
        '127.0.0.1:$metricsPort',
        '--config',
        '${tmp.path}/state/cloudflared/config.yml',
        'run',
      ]);
      expect(
        c.tunnelCommand!.join(' '),
        isNot(contains(_secret)),
        reason: 'no secret in process arguments',
      );
      final yaml = c.tunnel.yaml(8787);
      expect(yaml, contains('hostname: ai-bridge.example.com'));
      expect(yaml, contains('service: http://127.0.0.1:8787'));
      expect(
        yaml,
        contains('service: http_status:404'),
        reason: 'nothing else is routed',
      );
      expect(yaml, isNot(contains(_secret)));
    });

    test('6. invalid hostname, quick-tunnel hostname or missing tunnel', () {
      expect(
        config(named(host: 'not a host')).tunnel.problem,
        contains('not a valid hostname'),
      );
      expect(
        config(named(host: 'x.trycloudflare.com')).tunnel.problem,
        contains('not trycloudflare.com'),
      );
      final none = config({
        'mode': 'named',
        'named': {'hostname': 'a.example.com'},
      });
      expect(none.tunnel.problem, contains('tunnel.named.tunnel'));
      expect(
        none.tunnelCommand,
        isNull,
        reason: 'never a quick tunnel instead',
      );
      expect(config({'mode': 'bogus'}).tunnel.problem, contains('"bogus"'));
    });

    test('14. existing quick-tunnel configurations work unchanged', () {
      final legacy = config({
        'command': [
          'cloudflared',
          'tunnel',
          '--no-autoupdate',
          '--url',
          'http://127.0.0.1:8787',
        ],
      });
      expect(legacy.tunnel.mode, TunnelMode.quick);
      expect(legacy.tunnelCommand, [
        'cloudflared',
        'tunnel',
        '--no-autoupdate',
        '--url',
        'http://127.0.0.1:8787',
      ]);
      expect(
        config({'mode': 'quick'}).tunnelCommand!.last,
        'http://127.0.0.1:8787',
      );
      expect(config(null).tunnel.mode, TunnelMode.none);
      expect(config(null).tunnelCommand, isNull);
    });

    test(
      'a UUID tunnel finds its credentials in ~/.cloudflared by default',
      () {
        final c = config({
          'mode': 'named',
          'named': {
            'hostname': 'a.example.com',
            'tunnel': '11111111-2222-3333-4444-555555555555',
          },
        });
        expect(
          c.tunnel.named!.credentialsFile,
          endsWith('/.cloudflared/11111111-2222-3333-4444-555555555555.json'),
        );
      },
    );
  });

  group('named tunnel process', () {
    test('2-3-9. starts, connects, survives a bridge restart with the same '
        'hostname, and is restarted after it exits', () async {
      final c = config(named());
      var m = manager(c);
      await m.startOrAdopt();
      final yml = File(TunnelSettings.configPath(c.stateDir));
      expect(
        yml.statSync().mode & 63,
        0,
        reason: 'generated config is private',
      );
      final pid = await TunnelManager.runningPid(c);
      expect(pid, isNotNull);
      await until('connected', () async => state(c)['connected'] == true);
      expect(m.publicUrl, 'https://ai-bridge.example.com');
      expect(File('${c.stateDir}/public_url').existsSync(), isFalse);
      // Bridge restart (./bridge restart leaves the keep marker).
      m.keepMarker.writeAsStringSync('1');
      m.shutdown();
      m = manager(c);
      await m.startOrAdopt();
      expect(
        await TunnelManager.runningPid(c),
        pid,
        reason: 'same tunnel adopted',
      );
      expect(m.publicUrl, 'https://ai-bridge.example.com');
      // The process dies: restarted with the same hostname.
      Process.killPid(pid!, ProcessSignal.sigkill);
      await until('restarted', () async {
        final p = await TunnelManager.runningPid(c);
        return p != null && p != pid;
      });
      expect(state(c)['restarts'], hasLength(1));
      await until('connected again', () async => state(c)['connected'] == true);
      m.shutdown();
      expect(
        await TunnelManager.runningPid(c),
        isNull,
        reason: 'down stops it',
      );
      final logs = [
        for (final f in Directory(
          c.stateDir,
        ).listSync(recursive: true).whereType<File>())
          f.readAsStringSync(),
      ].join();
      expect(
        logs,
        isNot(contains(_secret)),
        reason: '15. credentials never copied or logged',
      );
    });

    test(
      '5. network outage: reported as not connected, then recovered',
      () async {
        final c = config(named());
        final m = manager(c);
        await m.startOrAdopt();
        await until('connected', () async => state(c)['connected'] == true);
        final outage = File('${c.stateDir}/cloudflared/OUTAGE')
          ..writeAsStringSync('');
        await until('disconnected', () async => state(c)['connected'] == false);
        final pid = await TunnelManager.runningPid(c);
        outage.deleteSync();
        await until('reconnected', () async => state(c)['connected'] == true);
        expect(
          await TunnelManager.runningPid(c),
          pid,
          reason: 'no restart needed',
        );
        m.shutdown();
      },
    );

    test(
      '8-10. missing credentials: not started, no quick-tunnel fallback',
      () async {
        final c = config(named(credentials: '${tmp.path}/missing.json'));
        final m = manager(c);
        await m.startOrAdopt();
        expect(await TunnelManager.runningPid(c), isNull);
        expect(File('${c.stateDir}/public_url').existsSync(), isFalse);
        expect(state(c)['state'], 'blocked');
        expect('${state(c)['reason']}', contains('does not exist'));
        final ps = '${Process.runSync('ps', ['-axo', 'command=']).stdout}';
        expect(ps.contains('${tmp.path}/bin/cloudflared'), isFalse);
        m.shutdown();
      },
    );

    test('a crash loop stops restarting and is reported', () async {
      final c = config(named());
      final m = manager(c);
      await m.startOrAdopt();
      for (var i = 0; i < 6; i++) {
        final p = await TunnelManager.runningPid(c);
        if (p != null) Process.killPid(p, ProcessSignal.sigkill);
        await until(
          'exit noticed',
          () async =>
              await TunnelManager.runningPid(c) != p ||
              state(c)['state'] == 'failed',
        );
        if (state(c)['state'] == 'failed') break;
        await until(
          'restarted',
          () async =>
              await TunnelManager.runningPid(c) != null ||
              state(c)['state'] == 'failed',
        );
      }
      await until('failed', () async => state(c)['state'] == 'failed');
      expect('${state(c)['reason']}', contains('not restarting'));
      m.shutdown();
    });
  });

  group('quick tunnels', () {
    test(
      '14. an unsigned quick tunnel from an older bridge is adopted (URL kept)',
      () async {
        final c = config({
          'command': [
            '$bin/cloudflared',
            'tunnel',
            '--no-autoupdate',
            '--url',
            'http://127.0.0.1:8787',
          ],
        });
        Directory(c.stateDir).createSync(recursive: true);
        final old = await Process.start('$bin/cloudflared', [
          'tunnel',
          '--no-autoupdate',
          '--url',
          'http://127.0.0.1:8787',
        ], mode: ProcessStartMode.detached);
        File('${c.stateDir}/tunnel.pid').writeAsStringSync('${old.pid}');
        File(
          '${c.stateDir}/public_url',
        ).writeAsStringSync('https://old-url.trycloudflare.com');
        final m = manager(c);
        await m.startOrAdopt();
        expect(await TunnelManager.runningPid(c), old.pid);
        expect(m.publicUrl, 'https://old-url.trycloudflare.com');
        m.shutdown();
      },
    );

    test(
      'switching to named keeps the quick tunnel for the transition',
      () async {
        final quick = config({
          'command': [
            '$bin/cloudflared',
            'tunnel',
            '--no-autoupdate',
            '--url',
            'http://127.0.0.1:8787',
          ],
        });
        var m = manager(quick);
        await m.startOrAdopt();
        final quickPid = await TunnelManager.runningPid(quick);
        await until(
          'quick URL',
          () async => File('${quick.stateDir}/public_url').existsSync(),
        );
        m.keepMarker.writeAsStringSync('1');
        m.shutdown();
        final c = config(named());
        m = manager(c);
        await m.startOrAdopt();
        final namedPid = await TunnelManager.runningPid(c);
        expect(namedPid, isNot(quickPid));
        expect(
          processAlive(quickPid),
          isTrue,
          reason: 'ChatGPT may still use it',
        );
        expect(File('${c.stateDir}/public_url_legacy').existsSync(), isTrue);
        final st = await SystemStatus.collect(c, probePublic: false);
        expect(st.render(), contains('Temporary tunnel'));
        expect(TunnelManager.retireLegacy(c.stateDir), quickPid);
        await until('quick stopped', () async => !processAlive(quickPid));
        m.shutdown();
      },
    );
  });

  group('status and doctor', () {
    Probe probe(Map<String, int?> codes) => (method, url) async {
      for (final e in codes.entries) {
        if ('$method $url'.endsWith(e.key)) return (e.value, '{}');
      }
      return (null, '');
    };

    test(
      '13. a healthy named tunnel: process, Cloudflare, HTTPS and auth',
      () async {
        final c = config(named());
        final m = manager(c);
        await m.startOrAdopt();
        await until('connected', () async => state(c)['connected'] == true);
        final st = await SystemStatus.collect(
          c,
          probe: (method, url) async => url.endsWith('/ready')
              ? (200, '')
              : url == 'https://ai-bridge.example.com/healthz'
              ? (200, '{"ok":true}')
              : method == 'POST' &&
                    url == 'https://ai-bridge.example.com/mcp'
              ? (401, '')
              : (null, ''),
          resolve: (_) async => true,
        );
        final text = st.render();
        expect(
          text,
          contains(
            'https://ai-bridge.example.com/mcp — cloudflared running',
          ),
        );
        expect(text, contains('connected to Cloudflare'));
        expect(text, contains('Public HTTPS:'));
        expect(text, contains('reachable (https://ai-bridge.example.com)'));
        expect(
          text,
          contains('required (an unauthenticated MCP request was rejected)'),
        );
        expect(text, isNot(contains('trycloudflare')));
        m.shutdown();
      },
    );

    test(
      '6-7. DNS missing, Cloudflare error and missing authentication are reported',
      () async {
        final c = config(named());
        final m = manager(c);
        await m.startOrAdopt();
        Future<String> render(Probe p, bool dns) async =>
            (await SystemStatus.collect(
              c,
              probe: p,
              resolve: (_) async => dns,
            )).render();
        final noDns = await render(probe({'/ready': 200}), false);
        expect(noDns, contains('does not resolve'));
        expect(noDns, contains('cloudflared tunnel route dns'));
        final cfError = await render(
          probe({'/ready': 200, '/healthz': 530}),
          true,
        );
        expect(cfError, contains('HTTP 530'));
        expect(cfError, contains('Cloudflare cannot reach the tunnel'));
        final open = await render(
          probe({
            '/ready': 200,
            'GET https://ai-bridge.example.com/healthz': 200,
            'POST https://ai-bridge.example.com/mcp': 200,
          }),
          true,
        );
        expect(open, contains('SECURITY'));
        expect(open, contains('NOT ENFORCED'));
        final notConnected = await render(probe({'/ready': 503}), true);
        expect(notConnected, contains('NOT connected to Cloudflare'));
        m.shutdown();
      },
    );

    test(
      '8. missing credentials in status: no temporary tunnel instead',
      () async {
        final c = config(named(credentials: '${tmp.path}/missing.json'));
        Directory(c.stateDir).createSync(recursive: true);
        final text = (await SystemStatus.collect(
          c,
          probePublic: false,
        )).render();
        expect(text, contains('NOT RUNNING'));
        expect(text, contains('No temporary tunnel is used instead'));
        expect(text, contains('./bridge tunnel setup'));
      },
    );

    test(
      'doctor: DNS not on Cloudflare, credential privacy and location',
      () async {
        final c = config(named());
        var checks = await tunnelChecks(
          c,
          root: '/repo',
          ns: (_) async => [
            'curitiba.ns.porkbun.com.',
            'maceio.ns.porkbun.com.',
          ],
          resolve: (_) async => false,
        );
        final dns = checks.firstWhere(
          (x) => x.name == 'DNS managed by Cloudflare',
        );
        expect(dns.ok, isFalse);
        expect(dns.detail, contains('porkbun'));
        expect(dns.fix, contains('name servers'));
        expect(
          checks.firstWhere((x) => x.name == 'Hostname resolves').ok,
          isFalse,
        );
        expect(
          checks.firstWhere((x) => x.name == 'Tunnel credentials').ok,
          isTrue,
        );
        Process.runSync('chmod', ['644', creds]);
        checks = await tunnelChecks(
          c,
          root: tmp.path,
          ns: (_) async => ['ada.ns.cloudflare.com.', 'bob.ns.cloudflare.com.'],
          resolve: (_) async => true,
        );
        final cr = checks.firstWhere((x) => x.name == 'Tunnel credentials');
        expect(cr.ok, isFalse);
        expect(cr.detail, contains('readable by other users'));
        expect(cr.detail, contains('INSIDE the repository'));
        expect(cr.detail, isNot(contains(_secret)));
        expect(
          checks.firstWhere((x) => x.name == 'DNS managed by Cloudflare').ok,
          isTrue,
        );
      },
    );
  });

  group('public exposure through a tunnel (local server)', () {
    late TestProject tp;
    late BridgeHttpServer server;
    late ExecutionManager executions;
    setUp(() async {
      tp = TestProject.create();
      final c = tp.config();
      Directory(c.stateDir).createSync(recursive: true);
      final pass = OwnerPassphrase('${c.stateDir}/owner.json')
        ..set('tunnel test passphrase');
      executions = ExecutionManager(c);
      await executions.init();
      server =
          BridgeHttpServer(
              config: c,
              mcp: McpProtocol(BridgeTools(c, executions)),
              oauth: OAuthServer(
                storePath: '${c.stateDir}/oauth.json',
                passphrase: pass,
                allowedRedirectPrefixes: c.allowedRedirectPrefixes,
              ),
            )
            ..details = () => {
              'tunnel': {'mode': 'named'},
            };
      await server.start();
    });
    tearDown(() async {
      executions.dispose();
      await server.close();
      tp.dispose();
    });

    Future<(int, String)> send(
      String method,
      String path,
      Map<String, String> headers,
    ) async {
      final client = HttpClient();
      final req = await client.openUrl(
        method,
        Uri.parse('http://127.0.0.1:${server.port}$path'),
      );
      headers.forEach(req.headers.set);
      if (method == 'POST') {
        req.headers.contentType = ContentType.json;
        req.write('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
      }
      final res = await req.close();
      final body = await res.transform(utf8.decoder).join();
      client.close(force: true);
      return (res.statusCode, body);
    }

    const tunnel = {
      'Host': 'ai-bridge.example.com',
      'Cf-Connecting-Ip': '203.0.113.9',
      'X-Forwarded-Proto': 'https',
    };

    test(
      '7. authentication is required and enforced through the tunnel',
      () async {
        expect((await send('POST', '/mcp', tunnel)).$1, 401);
        expect(
          (await send('POST', '/mcp', {
            ...tunnel,
            'Authorization': 'Bearer forged-token',
          })).$1,
          401,
        );
        expect(
          (await send('GET', '/monitor', tunnel)).$1,
          isNot(200),
          reason: 'dashboard stays local',
        );
        expect(
          (await send('GET', '/healthz/detail', tunnel)).$1,
          404,
          reason: 'health details stay local',
        );
        final meta = await send(
          'GET',
          '/.well-known/oauth-protected-resource',
          tunnel,
        );
        expect(
          meta.$2,
          contains('https://ai-bridge.example.com'),
          reason: 'OAuth uses the stable hostname',
        );
        final local = await send('GET', '/healthz/detail', {});
        expect(local.$1, 200);
        expect(local.$2, contains('"auth"'));
        expect(local.$2, isNot(contains('Bearer')));
      },
    );
  });
}
