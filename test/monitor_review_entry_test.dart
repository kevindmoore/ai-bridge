import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

const _host = 'ai-bridge.example.com';
const _pass = 'remote monitor passphrase';

/// Remote sign-in through the relay: signed out, only the dashboard root redirects to sign-in; everything else is a
/// plain 401. Signing in always ends on the dashboard, whatever `next` a caller supplies (no open redirect), and a
/// wrong passphrase issues no session.
void main() {
  late TestProject tp;
  late ExecutionManager manager;
  late MonitorService service;
  late BridgeHttpServer server;
  late OAuthServer oauth;
  late HttpClient client;

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath);
    final stateDir = config.stateDir;
    Directory(stateDir).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    final passphrase = OwnerPassphrase('$stateDir/owner.json')..set(_pass);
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
            webRoot: legacyMonitorWebRoot,
            port: () => server.port,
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

  Future<(int, HttpHeaders, String)> send(
    String method,
    String path, {
    String? form,
    String? accept,
    String? session,
  }) async {
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${server.relayPort}$path'),
    );
    req.followRedirects = false;
    req.headers
      ..set('host', _host)
      ..set('x-forwarded-for', '203.0.113.9')
      ..set('x-forwarded-proto', 'https');
    if (method != 'GET') req.headers.set('origin', 'https://$_host');
    if (accept != null) req.headers.set('accept', accept);
    if (session != null) {
      req.headers.set('cookie', '$remoteSessionCookie=$session');
    }
    if (form != null) {
      req.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      req.write(form);
    }
    final res = await req.close();
    return (
      res.statusCode,
      res.headers,
      await res.transform(utf8.decoder).join(),
    );
  }

  const html = 'text/html,application/xhtml+xml';
  final good = 'passphrase=${Uri.encodeQueryComponent(_pass)}';

  test('signed out, the dashboard root redirects to sign-in', () async {
    for (final path in ['/monitor', '/monitor/']) {
      final r = await send('GET', path, accept: html);
      expect(
        [r.$1, r.$2.value('location')],
        [303, '/monitor/login'],
        reason: path,
      );
    }
  });

  test('everything else signed out is 401 with no redirect', () async {
    for (final (path, accept) in [
      ('/monitor/api/approvals', html),
      ('/monitor/api/approvals', 'application/json'),
      ('/monitor/preview/', html),
      ('/monitor/some/page', html),
    ]) {
      final r = await send('GET', path, accept: accept);
      expect(r.$1, 401, reason: '$path $accept');
      expect(r.$2.value('location'), isNull, reason: path);
    }
    final post = await send('POST', '/monitor/api/approvals', form: '{}');
    expect(post.$1, 401);
  });

  test('signing in issues an ordinary session and opens the dashboard', () async {
    final page = await send('GET', '/monitor/login');
    expect(page.$1, 200);
    expect(page.$3, contains('action="/monitor/login"'));
    final done = await send('POST', '/monitor/login', form: good);
    expect([done.$1, done.$2.value('location')], [303, '/monitor']);
    final cookie = done.$2[HttpHeaders.setCookieHeader]!.single;
    expect(cookie, contains('$remoteSessionCookie='));
    final token = RegExp(
      '$remoteSessionCookie=([^;]+)',
    ).firstMatch(cookie)!.group(1)!;
    expect((await send('GET', '/monitor', session: token)).$1, isNot(401));
  });

  test('a wrong passphrase stays on sign-in and issues no session', () async {
    final r = await send('POST', '/monitor/login', form: 'passphrase=wrong');
    expect(r.$1, 401);
    expect(r.$3, contains('action="/monitor/login"'));
    expect(r.$2[HttpHeaders.setCookieHeader], isNull);
    expect(r.$2.value('location'), isNull);
  });

  test('no caller-supplied next is ever followed (no open redirect)', () async {
    for (final next in [
      'https://evil.example/',
      '//evil.example/',
      '/monitor/../login',
      '/monitor/api/approvals',
      '',
    ]) {
      final page = await send(
        'GET',
        '/monitor/login?next=${Uri.encodeQueryComponent(next)}',
      );
      expect(page.$3, contains('action="/monitor/login"'), reason: next);
      final done = await send(
        'POST',
        '/monitor/login?next=${Uri.encodeQueryComponent(next)}',
        form: good,
      );
      expect(
        [done.$1, done.$2.value('location')],
        [303, '/monitor'],
        reason: next,
      );
    }
  });
}
