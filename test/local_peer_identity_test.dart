import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

/// The Monitor's local-account check: same account admitted, another account
/// refused, an unverifiable identity refused as a temporary failure (never as
/// another account, never admitted), one lookup per live connection.
void main() {
  group('identify', () {
    test('an inconclusive lookup is unverifiable after one bounded retry, '
        'never another account and never admitted', () async {
      var calls = 0;
      final peer = LocalPeer(
        uid: 501,
        retryDelay: Duration.zero,
        lookup: (_, _) async {
          calls++;
          return (uid: null, conclusive: false);
        },
      );
      final req = await _loopbackRequest();
      expect(await peer.identify(req), PeerIdentity.unverifiable);
      expect(await peer.sameUser(req), isFalse);
      expect(calls, 4);
    });

    test('a failed first lookup recovers on its retry', () async {
      var calls = 0;
      final peer = LocalPeer(
        uid: 501,
        retryDelay: Duration.zero,
        lookup: (_, _) async {
          if (calls++ == 0) throw const ProcessException('lsof', [], 'busy');
          return (uid: 501, conclusive: true);
        },
      );
      expect(await peer.identify(await _loopbackRequest()), PeerIdentity.same);
      expect(calls, 2);
    });

    test('a delayed lookup still verifies the same account', () async {
      final peer = LocalPeer(
        uid: 501,
        lookup: (_, _) async {
          await Future<void>.delayed(const Duration(milliseconds: 400));
          return (uid: 501, conclusive: true);
        },
      );
      expect(await peer.identify(await _loopbackRequest()), PeerIdentity.same);
    });

    test('a positively different account is different', () async {
      final peer = LocalPeer(
        uid: 501,
        lookup: (_, _) async => (uid: 502, conclusive: true),
      );
      expect(
        await peer.identify(await _loopbackRequest()),
        PeerIdentity.different,
      );
    });

    test('the real system lookup: this process is the same account; the '
        'kernel connection table agrees', () async {
      final req = await _loopbackRequest();
      expect(await LocalPeer().identify(req), PeerIdentity.same);
      // The kernel-table lookup alone, under the same policy as every real
      // lookup: one bounded attempt may be inconclusive (netstat or ps did not
      // answer within LocalPeer.lookupBound while parallel suites load the
      // machine), which production retries once and otherwise answers with a
      // retryable 503. A single unretried call (as this test made before)
      // fails on that documented outcome; a wrong account never passes here.
      expect(
        await LocalPeer(lookup: LocalPeer.netstatOwner).identify(req),
        PeerIdentity.same,
      );
    });

    test('reproduction: a client that vanished before the check is '
        'unverifiable with the real lookup (formerly "another macOS account")',
        () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final got = server.first;
      final socket = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      socket.write(
        'GET / HTTP/1.1\r\nHost: 127.0.0.1:${server.port}\r\n\r\n',
      );
      await socket.flush();
      final req = await got;
      // The stalled Bridge only gets to the check after the browser's
      // connection is gone.
      socket.destroy();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final ci = req.connectionInfo!;
      final owner = await LocalPeer.systemOwner(
        ci.remoteAddress,
        ci.remotePort,
      );
      expect(owner.uid, isNull, reason: 'no process holds the client end');
      expect(
        await LocalPeer(retryDelay: Duration.zero).identify(req),
        PeerIdentity.unverifiable,
      );
      unawaited(req.response.close().catchError((_) {}));
    });
  });

  group('the Monitor listener', () {
    late TestProject tp;
    late ExecutionManager manager;
    late MonitorService service;
    late BridgeHttpServer server;
    late HttpClient client;
    late List<int> clientPorts;
    late Future<PeerOwner> Function() answer;

    setUp(() async {
      tp = TestProject.create();
      final config = tp.config(executable: fakeClaudePath);
      Directory(config.stateDir).createSync(recursive: true);
      manager = ExecutionManager(config);
      await manager.init();
      server = BridgeHttpServer(
        config: config,
        mcp: McpProtocol(BridgeTools(config, manager)),
      );
      service = MonitorService(manager);
      clientPorts = [];
      answer = () async => (uid: 501, conclusive: true);
      server.monitor = MonitorRoutes(
        service: service,
        peer: LocalPeer(
          uid: 501,
          retryDelay: Duration.zero,
          connections: server.connections,
          lookup: (_, port) {
            clientPorts.add(port);
            return answer();
          },
        ),
        webRoot: monitorWebRoot,
        port: () => server.port,
      );
      await server.start();
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      service.dispose();
      manager.dispose();
      await server.close();
      tp.dispose();
    });

    Future<(int, Map<String, String>, String)> get(String path) async {
      final req = await client.getUrl(
        Uri.parse('http://127.0.0.1:${server.port}$path'),
      );
      final res = await req.close();
      final h = <String, String>{};
      res.headers.forEach((k, v) => h[k] = v.join(';'));
      return (res.statusCode, h, await res.transform(utf8.decoder).join());
    }

    test('one check per kept-alive connection; a new connection is checked '
        'again', () async {
      for (var i = 0; i < 5; i++) {
        expect((await get('/monitor/api/overview')).$1, 200);
      }
      expect(clientPorts, hasLength(1));
      client.close(force: true);
      client = HttpClient();
      expect((await get('/monitor/api/overview')).$1, 200);
      expect(clientPorts, hasLength(2));
    });

    test('concurrent requests during a slow lookup share each connection\'s '
        'single check and are all admitted', () async {
      answer = () async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return (uid: 501, conclusive: true);
      };
      final results = await Future.wait([
        for (var i = 0; i < 4; i++) get('/monitor/api/overview'),
      ]);
      expect(results.map((r) => r.$1), everyElement(200));
      expect(clientPorts.toSet().length, clientPorts.length);
    });

    test('a same-account request survives a blocked event loop during the '
        'lookup', () async {
      answer = () async {
        sleep(const Duration(seconds: 2));
        return (uid: 501, conclusive: true);
      };
      expect((await get('/monitor/api/overview')).$1, 200);
    });

    test('an unverifiable identity is refused with a retryable 503 and no '
        'data; it is not remembered, so the next request can pass', () async {
      answer = () async => (uid: null, conclusive: false);
      final (s, h, body) = await get('/monitor/api/overview');
      expect(s, 503);
      expect(h['retry-after'], '2');
      expect(jsonDecode(body), {
        'error': 'identity_unverified',
        'retryable': true,
      });
      answer = () async => (uid: 501, conclusive: true);
      expect((await get('/monitor/api/overview')).$1, 200);
    });

    test('another account is still refused with 403 and no data, on every '
        'path', () async {
      answer = () async => (uid: 502, conclusive: true);
      for (final p in [
        '/monitor',
        '/monitor/api/overview',
        '/monitor/api/approvals',
      ]) {
        final (s, _, body) = await get(p);
        expect(s, 403, reason: p);
        expect(jsonDecode(body), {'error': 'other_user'});
      }
    });

    test('a closed connection forgets its answer', () async {
      expect((await get('/monitor/api/overview')).$1, 200);
      expect(server.connections.length, 1);
      client.close(force: true);
      for (var i = 0; i < 50 && server.connections.length > 0; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(server.connections.length, 0);
    });
  });
}

Future<HttpRequest> _loopbackRequest() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final got = server.first;
  final client = HttpClient();
  final req = await client.getUrl(
    Uri.parse('http://127.0.0.1:${server.port}/'),
  );
  unawaited(req.close().then((r) => r.drain<void>()).catchError((_) {}));
  final r = await got;
  addTearDown(() async {
    await r.response.close();
    client.close(force: true);
    await server.close(force: true);
  });
  return r;
}
