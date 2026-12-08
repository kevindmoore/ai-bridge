import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

const _host = 'ai-bridge.example.com';
const _pass = 'remote monitor passphrase';

/// Remote dashboard access through the relay listener, exactly as Caddy
/// forwards it (Host, X-Forwarded-For, X-Forwarded-Proto https).
void main() {
  late TestProject tp;
  late ExecutionManager manager;
  late MonitorService service;
  late BridgeHttpServer server;
  late OAuthServer oauth;
  late OwnerPassphrase passphrase;
  late HttpClient client;
  late String stateDir;

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath);
    stateDir = config.stateDir;
    Directory(stateDir).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    passphrase = OwnerPassphrase('$stateDir/owner.json')..set(_pass);
    oauth = OAuthServer(
      storePath: '$stateDir/oauth.json',
      passphrase: passphrase,
      allowedRedirectPrefixes: config.allowedRedirectPrefixes,
    );
    server = BridgeHttpServer(
      config: config,
      mcp: McpProtocol(BridgeTools(config, manager)),
      oauth: oauth,
    );
    service = MonitorService(manager);
    server.monitor =
        MonitorRoutes(
            service: service,
            webRoot: monitorWebRoot,
            port: () => server.port,
            allowStop: true,
          )
          ..remote = RemoteMonitorAccess(
            hostname: _host,
            sessionsPath: '$stateDir/monitor_remote_sessions.json',
            passphrasePath: passphrase.path,
            checkOwner: (p) => oauth.verifyOwner(p, surface: 'test'),
          );
    await server.start();
    await server.startRelay(0, _host);
    client = HttpClient();
  });

  tearDown(() async {
    client.close(force: true);
    await manager.stopAll();
    service.dispose();
    manager.dispose();
    await server.close();
    tp.dispose();
  });

  /// A request through the relay listener (or the local one).
  Future<(int, HttpHeaders, String)> send(
    String method,
    String path, {
    String? session,
    String? origin = 'https://$_host',
    bool https = true,
    bool local = false,
    String? form,
    Map<String, String> headers = const {},
  }) async {
    final port = local ? server.port : server.relayPort!;
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:$port$path'),
    );
    req.followRedirects = false;
    if (!local) {
      req.headers
        ..set('host', _host)
        ..set('x-forwarded-for', '203.0.113.9');
      if (https) req.headers.set('x-forwarded-proto', 'https');
    }
    if (method != 'GET' && origin != null) req.headers.set('origin', origin);
    if (session != null) {
      req.headers.set('cookie', '$remoteSessionCookie=$session');
    }
    headers.forEach(req.headers.set);
    if (form != null) {
      req.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      req.write(form);
    }
    final res = await req.close();
    if (res.headers.contentType?.mimeType == 'text/event-stream') {
      await res.listen(null).cancel(); // A live stream never ends by itself.
      return (res.statusCode, res.headers, '');
    }
    return (
      res.statusCode,
      res.headers,
      await res.transform(utf8.decoder).join(),
    );
  }

  Future<String> signIn() async {
    final (status, headers, _) = await send(
      'POST',
      '/monitor/login',
      form: 'passphrase=${Uri.encodeQueryComponent(_pass)}',
    );
    expect(status, 303);
    expect(headers.value('location'), '/monitor');
    final cookie = headers[HttpHeaders.setCookieHeader]!.single;
    expect(cookie, startsWith('$remoteSessionCookie='));
    expect(cookie, allOf(contains('Secure'), contains('HttpOnly')));
    expect(cookie, contains('SameSite=Strict'));
    expect(cookie, contains('Path=/'));
    return cookie.split(';').first.split('=').sublist(1).join('=');
  }

  group('remote auth enforced', () {
    test('nothing without a session: no page data, logs or prompts', () async {
      final e = manager.start('demo', 'Secret assignment text. MODE=edit now.');
      await manager.waitFor(e.id, const Duration(seconds: 30));
      final page = await send('GET', '/monitor');
      expect([page.$1, page.$2.value('location')], [303, '/monitor/login']);
      for (final p in [
        '/monitor/api/overview',
        '/monitor/api/bridge-events',
        '/monitor/api/diagnostics',
        '/monitor/main.dart.js',
        '/monitor/flutter_bootstrap.js',
        '/monitor/api/executions/${e.id}',
        '/monitor/api/executions/${e.id}/prompt',
        '/monitor/api/executions/${e.id}/events',
        '/monitor/api/executions/${e.id}/stream',
        '/monitor/api/executions/${e.id}/artifact?name=stream',
      ]) {
        final (status, _, body) = await send('GET', p);
        expect(status, 401, reason: p);
        expect(body, isNot(contains('Secret assignment')), reason: p);
      }
      final login = await send('GET', '/monitor/login');
      expect(login.$1, 200);
      expect(login.$3, contains('name="passphrase"'));
      // A forged or unknown session is no session.
      expect(
        (await send('GET', '/monitor/api/overview', session: 'forged')).$1,
        401,
      );
    });

    test('a phone browser\'s real sign-in post (Origin: null) works', () async {
      // Under the site's Referrer-Policy: no-referrer, browsers send
      // Origin: null on form posts, with Sec-Fetch-Site: same-origin.
      Future<int> post(String? origin, String? site) async => (await send(
        'POST',
        '/monitor/login',
        origin: origin,
        headers: {'sec-fetch-site': ?site},
        form: 'passphrase=${Uri.encodeQueryComponent(_pass)}',
      )).$1;
      expect(await post('null', 'same-origin'), 303);
      expect(await post(null, 'same-origin'), 303);
      expect(await post('null', 'cross-site'), 403);
      expect(await post('null', null), 403);
      expect(await post('https://evil.example', 'same-origin'), 403);
      expect(await post('https://evil.example', null), 403);
    });

    test(
      'wrong passphrase, shared lockout, cross-site and plain HTTP',
      () async {
        final bad = await send(
          'POST',
          '/monitor/login',
          form: 'passphrase=nope',
        );
        expect(bad.$1, 401);
        expect(bad.$2[HttpHeaders.setCookieHeader], isNull);
        final cross = await send(
          'POST',
          '/monitor/login',
          origin: 'https://evil.example',
          form: 'passphrase=${Uri.encodeQueryComponent(_pass)}',
        );
        expect(cross.$1, 403);
        final plain = await send('GET', '/monitor/login', https: false);
        expect(plain.$1, 403);
        for (var i = 0; i < 4; i++) {
          await send('POST', '/monitor/login', form: 'passphrase=nope');
        }
        // Locked after five failures, even with the right passphrase, and
        // the OAuth consent shares the same count.
        final locked = await send(
          'POST',
          '/monitor/login',
          form: 'passphrase=${Uri.encodeQueryComponent(_pass)}',
        );
        expect(locked.$1, 429);
        expect(locked.$3, contains('./bridge unlock'));
        expect(oauth.verifyOwner(_pass, surface: 'test'), isNull);
        // The owner's local `./bridge unlock` ends the lockout at once.
        oauth.unlock();
        final unlocked = await send(
          'POST',
          '/monitor/login',
          form: 'passphrase=${Uri.encodeQueryComponent(_pass)}',
        );
        expect(unlocked.$1, 303);
      },
    );

    test('signed-in owner reads and viewer cannot mutate', () async {
      final e = manager.start('demo', 'Do it. MODE=edit now.');
      await manager.waitFor(e.id, const Duration(seconds: 30));
      final s = await signIn();
      final stored = File(
        '$stateDir/monitor_remote_sessions.json',
      ).readAsStringSync();
      expect(stored, isNot(contains(s)), reason: 'only a hash is stored');

      final page = await send('GET', '/monitor', session: s);
      expect(page.$1, 200);
      expect(
        page.$3,
        anyOf(
          contains('AI Bridge Monitor'),
          contains('<title>Bridge Monitor</title>'),
        ),
      );
      final (status, _, body) = await send(
        'GET',
        '/monitor/api/overview',
        session: s,
      );
      expect(status, 200);
      final o = jsonDecode(body) as Map;
      expect([o['read_only'], o['allow_stop']], [true, true]);
      final sum = await send(
        'GET',
        '/monitor/api/executions/${e.id}',
        session: s,
      );
      expect((jsonDecode(sum.$3) as Map)['progress'], isNotNull);
      final stream = await send(
        'GET',
        '/monitor/api/executions/${e.id}/stream',
        session: s,
      );
      expect(stream.$1, 200);
      expect(stream.$2.contentType?.mimeType, 'text/event-stream');

      // Explicit viewers cannot use the owner's lifecycle controls.
      final sessionFile = File('$stateDir/monitor_remote_sessions.json');
      final data = jsonDecode(sessionFile.readAsStringSync()) as Map;
      ((data['sessions'] as List).last as Map)['role'] = 'viewer';
      sessionFile.writeAsStringSync(jsonEncode(data));
      for (final (path, json) in [
        (
          '/monitor/api/projects/demo/automation',
          {'action': 'pause', 'confirm': 'demo'},
        ),
        ('/monitor/api/executions/${e.id}/stop', {'confirm': e.id}),
      ]) {
        final req = await send(
          'POST',
          path,
          session: s,
          headers: {
            'x-bridge-monitor-action': path.endsWith('stop')
                ? 'stop'
                : 'automation',
            'content-type': 'application/json',
          },
          form: jsonEncode(json),
        );
        expect(req.$1, 403, reason: path);
        expect(req.$3, contains('owner_authentication_required'));
      }
      // Cross-origin reads with a valid session are refused too.
      final cross = await send(
        'GET',
        '/monitor/api/overview',
        session: s,
        headers: {
          'origin': 'https://evil.example',
          'sec-fetch-site': 'cross-site',
        },
      );
      expect(cross.$1, 403);
    });

    test(
      'sign-out and a passphrase change end sessions; survive restart',
      () async {
        final a = await signIn();
        final b = await signIn();
        // Sessions are persisted: a new access object (bridge restart) honours them.
        final restarted = RemoteMonitorAccess(
          hostname: _host,
          sessionsPath: '$stateDir/monitor_remote_sessions.json',
          passphrasePath: passphrase.path,
          checkOwner: (_) => false,
        );
        expect(restarted.valid(a), isTrue);
        final out = await send('POST', '/monitor/logout', session: a);
        expect(out.$1, 303);
        expect(
          (await send('GET', '/monitor/api/overview', session: a)).$1,
          401,
        );
        expect(
          (await send('GET', '/monitor/api/overview', session: b)).$1,
          200,
        );
        passphrase.set('a new passphrase');
        expect(
          (await send('GET', '/monitor/api/overview', session: b)).$1,
          401,
        );
      },
    );

    test('the local listener and other hosts are unchanged', () async {
      final s = await signIn();
      // A relay session never opens the local dashboard's proxied path.
      final local = await send(
        'GET',
        '/monitor/api/overview',
        local: true,
        session: s,
        headers: {'x-forwarded-for': '203.0.113.9'},
      );
      expect(local.$1, 404);
      final other = await send(
        'GET',
        '/monitor',
        headers: {'host': 'evil.example'},
      );
      expect(other.$1, 421);
      // MCP over the relay still requires its own OAuth token.
      final mcp = await send(
        'POST',
        '/mcp',
        session: s,
        origin: null,
        form: '{}',
      );
      expect(mcp.$1, 401);
    });

    test('without remote access the relay has no dashboard', () async {
      server.monitor!.remote = null;
      expect((await send('GET', '/monitor')).$1, 404);
      expect((await send('GET', '/monitor/login')).$1, 404);
    });
  });

  test('Caddy proxies /monitor only when remote_monitor is on', () {
    Map<String, dynamic> j(bool on) => {
      'mode': 'ssh_vps',
      'hostname': _host,
      'ssh_host': '203.0.113.10',
      'remote_monitor': on,
    };
    final off = caddySite(RelaySettings.parse(j(false), port: 8787));
    final on = caddySite(RelaySettings.parse(j(true), port: 8787));
    expect(off, isNot(contains('/monitor')));
    expect(on, contains(' /monitor /monitor/*'));
    expect(on, contains('request>headers>Cookie delete'));
  });
}
