import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:crypto/crypto.dart';
import 'package:test/test.dart';

import 'support.dart';

/// MCP Events (protocol 2026-07-28) against a simulated ChatGPT receiver:
/// it checks every Standard Webhooks signature itself and answers as a
/// scenario says. Nothing here proves what the real ChatGPT does.
final secret = 'whsec_${base64.encode(List<int>.generate(32, (i) => i + 1))}';
const callback = 'https://receiver.example.com/mcp-events/cb_1';

/// The receiver side of Standard Webhooks, written independently of the
/// bridge's signer.
bool verifies(String key, Map<String, String> h, List<int> body) {
  final mac = Hmac(sha256, base64.decode(key.substring(6))).convert(
    utf8.encode('${h['webhook-id']}.${h['webhook-timestamp']}.') + body,
  );
  final expected = 'v1,${base64.encode(mac.bytes)}';
  return h['webhook-signature']!.split(' ').contains(expected);
}

class Receiver {
  final calls = <({Uri url, Map<String, String> headers, List<int> body})>[];

  /// Answers by request: verification and event replies.
  int eventStatus = 200;
  List<int> statuses = [];
  String Function(String challenge) echo = (c) => c;
  int verifyStatus = 200;

  Future<WebhookResponse> send(
    Uri url,
    Map<String, String> headers,
    List<int> body,
  ) async {
    calls.add((url: url, headers: headers, body: body));
    expect(verifies(secret, headers, body), isTrue, reason: 'signed');
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (j['type'] == 'verification') {
      return (
        status: verifyStatus,
        body: jsonEncode({'challenge': echo('${j['challenge']}')}),
        error: null,
      );
    }
    final s = statuses.isNotEmpty ? statuses.removeAt(0) : eventStatus;
    return (status: s, body: '', error: null);
  }

  List<Map> get events => [
    for (final c in calls)
      if ((jsonDecode(utf8.decode(c.body)) as Map)['type'] == null)
        jsonDecode(utf8.decode(c.body)) as Map,
  ];
}

Map<String, Object?> subscribeParams({
  String project = 'demo',
  String url = callback,
  String key = '',
  Object? ttl = 0,
}) => {
  'name': executionCompleted,
  'arguments': {'project_id': project},
  'delivery': {
    'mode': 'webhook',
    'url': url,
    'secret': key.isEmpty ? secret : key,
  },
  'cursor': null,
  if (ttl != 0) 'ttlMs': ttl,
};

void main() {
  late TestProject tp;
  late ExecutionManager manager;
  late Receiver rx;
  late McpEventSubscriptions subs;
  late DateTime now;

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath, auth: AuthMode.none);
    Directory(config.stateDir).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    rx = Receiver();
    now = DateTime.utc(2026, 10, 26, 12);
    subs = McpEventSubscriptions(
      config.stateDir,
      projectIds: () => ['demo'],
      send: rx.send,
      clock: () => now,
    );
  });
  tearDown(() async {
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  McpEventOutbox outbox({List<Duration>? backoff}) => McpEventOutbox(
    tp.config().stateDir,
    subscriptions: subs,
    lookup: manager.get,
    send: rx.send,
    backoff: backoff ?? const [Duration.zero, Duration.zero, Duration.zero],
    clock: () => now,
  );

  Future<Execution> complete() async {
    final e = manager.start('demo', 'Do it. MODE=edit now.', allowRepeat: true);
    await manager.waitFor(e.id, const Duration(seconds: 30));
    return manager.get(e.id)!;
  }

  group('subscriptions', () {
    test('subscribe verifies the callback with a signed challenge first; '
        'ids are deterministic; refreshes are idempotent', () async {
      final r = await subs.subscribe('owner', subscribeParams());
      expect(r['id'], startsWith('sub_'));
      expect(r['cursor'], isNull);
      expect(r['truncated'], isFalse);
      expect(
        r['refreshBefore'],
        now.add(defaultSubscriptionTtl).toIso8601String(),
      );
      final challenge = rx.calls.single;
      expect(challenge.headers['webhook-id'], startsWith('msg_verification_'));
      expect(challenge.headers['X-MCP-Subscription-Id'], r['id']);
      // Same identity with reordered keys: same id, no second challenge.
      final again = await subs.subscribe('owner', {
        'cursor': null,
        'delivery': {'secret': secret, 'url': callback, 'mode': 'webhook'},
        'arguments': {'project_id': 'demo'},
        'name': executionCompleted,
      });
      expect(again['id'], r['id']);
      expect(rx.calls, hasLength(1));
      expect(subs.all(), hasLength(1));
      // Another principal is another subscription.
      final other = await subs.subscribe('someone', subscribeParams());
      expect(other['id'], isNot(r['id']));
    });

    test(
      'concurrent callback challenges merge projects without resurrecting unsubscribe',
      () async {
        final pending = <Completer<WebhookResponse>>[];
        final bodies = <Map>[];
        final racing = McpEventSubscriptions(
          tp.stateDir,
          projectIds: () => ['demo', 'other'],
          clock: () => now,
          send: (_, _, bytes) {
            bodies.add(jsonDecode(utf8.decode(bytes)) as Map);
            final c = Completer<WebhookResponse>();
            pending.add(c);
            return c.future;
          },
        );
        final a = racing.subscribe('owner', subscribeParams());
        final b = racing.subscribe('owner', subscribeParams(project: 'other'));
        for (var i = 0; i < 2; i++) {
          pending[i].complete((
            status: 200,
            body: jsonEncode({'challenge': bodies[i]['challenge']}),
            error: null,
          ));
        }
        await Future.wait([a, b]);
        expect(racing.activeFor('demo'), hasLength(1));
        expect(racing.activeFor('other'), hasLength(1));
        final changed = subscribeParams(
          key: 'whsec_${base64.encode(List<int>.filled(32, 8))}',
        );
        final refresh = racing.subscribe('owner', changed);
        final rejected = expectLater(refresh, throwsA(isA<McpProtocolError>()));
        racing.unsubscribe('owner', subscribeParams());
        pending.last.complete((
          status: 200,
          body: jsonEncode({'challenge': bodies.last['challenge']}),
          error: null,
        ));
        await rejected;
        expect(racing.activeFor('demo'), isEmpty);
        expect(racing.activeFor('other'), hasLength(1));
      },
    );

    test('unsubscribe fences a first callback still being verified', () async {
      final pending = Completer<WebhookResponse>();
      Map? body;
      final racing = McpEventSubscriptions(
        tp.stateDir,
        projectIds: () => ['demo'],
        send: (_, _, bytes) {
          body = jsonDecode(utf8.decode(bytes)) as Map;
          return pending.future;
        },
      );
      final creating = racing.subscribe('owner', subscribeParams());
      final rejected = expectLater(creating, throwsA(isA<McpProtocolError>()));
      racing.unsubscribe('owner', subscribeParams());
      pending.complete((
        status: 200,
        body: jsonEncode({'challenge': body!['challenge']}),
        error: null,
      ));
      await rejected;
      expect(racing.activeFor('demo'), isEmpty);
    });

    test('rejects bad secrets, plain HTTP, unknown projects and events', () {
      Future<void> bad(Map<String, Object?> p) => expectLater(
        subs.subscribe('owner', p),
        throwsA(isA<McpProtocolError>().having((e) => e.code, 'code', -32602)),
      );
      return Future.wait([
        bad(subscribeParams(key: 'nope')),
        bad(subscribeParams(key: 'whsec_${base64.encode([1, 2, 3])}')),
        bad(subscribeParams(url: 'http://receiver.example.com/x')),
        bad(subscribeParams(url: 'https://user:pw@receiver.example.com/x')),
        bad(subscribeParams(project: 'not-a-project')),
        bad({...subscribeParams(), 'name': 'something.else'}),
      ]);
    });

    test(
      'a failed challenge activates nothing (-32015 with a reason)',
      () async {
        rx.echo = (c) => 'wrong';
        await expectLater(
          subs.subscribe('owner', subscribeParams()),
          throwsA(
            isA<McpProtocolError>()
                .having((e) => e.code, 'code', callbackEndpointError)
                .having((e) => e.data!['reason'], 'reason', 'challenge_failed'),
          ),
        );
        rx
          ..echo = ((c) => c)
          ..verifyStatus = 500;
        await expectLater(
          subs.subscribe('owner', subscribeParams()),
          throwsA(
            isA<McpProtocolError>().having(
              (e) => e.data!['reason'],
              'reason',
              'http_500',
            ),
          ),
        );
        expect(subs.all(), isEmpty);
      },
    );

    test('lifetime: requested, minimum, none; expiry stops matching', () async {
      final short = await subs.subscribe('owner', subscribeParams(ttl: 1000));
      expect(
        short['refreshBefore'],
        now.add(minimumSubscriptionTtl).toIso8601String(),
      );
      final forever = await subs.subscribe('owner', subscribeParams(ttl: null));
      expect(forever['refreshBefore'], isNull);
      final day = await subs.subscribe(
        'owner',
        subscribeParams(ttl: const Duration(days: 1).inMilliseconds),
      );
      expect(
        day['refreshBefore'],
        now.add(const Duration(days: 1)).toIso8601String(),
      );
      expect(subs.activeFor('demo'), hasLength(1));
      now = now.add(const Duration(days: 2));
      expect(subs.activeFor('demo'), isEmpty, reason: 'expired');
      expect(subs.summary().single['state'], 'expired');
    });

    test('unsubscribe is idempotent and only for its principal', () async {
      await subs.subscribe('owner', subscribeParams());
      expect(subs.unsubscribe('someone', subscribeParams()), isEmpty);
      expect(subs.activeFor('demo'), hasLength(1));
      expect(subs.unsubscribe('owner', subscribeParams()), isEmpty);
      expect(subs.unsubscribe('owner', subscribeParams()), isEmpty);
      expect(subs.activeFor('demo'), isEmpty);
    });

    test('secrets are stored privately and never shown', () async {
      await subs.subscribe('owner', subscribeParams());
      final f = File('${tp.config().stateDir}/mcp_events/subscriptions.json');
      final mode = f.statSync().modeString();
      expect(mode, 'rw-------');
      expect(jsonEncode(subs.summary()), isNot(contains('whsec_')));
      expect(jsonEncode(subs.summary()), isNot(contains('/mcp-events/')));
    });
  });

  group('callback addresses', () {
    test('only public addresses; checked before connecting', () async {
      for (final a in [
        '127.0.0.1',
        '10.1.2.3',
        '172.16.0.1',
        '192.168.1.1',
        '169.254.1.1',
        '100.64.0.1',
        '0.0.0.0',
        '224.0.0.1',
        '::1',
        '::',
        'fc00::1',
        'fe80::1',
        '::ffff:127.0.0.1',
        '2001:db8::1',
      ]) {
        expect(isPublicAddress(InternetAddress(a)), isFalse, reason: a);
      }
      for (final a in ['8.8.8.8', '2.25.158.88', '2606:4700::1111']) {
        expect(isPublicAddress(InternetAddress(a)), isTrue, reason: a);
      }
      final r = await sendWebhook(
        Uri.parse('https://rebind.example.com/x'),
        const {},
        const [],
        lookup: (_) async => [InternetAddress('127.0.0.1')],
      );
      expect(r.status, isNull);
      expect(r.error, contains('non-public'));
    });
  });

  group('delivery', () {
    test(
      'signed, one event per POST, minimal data, receipt recorded',
      () async {
        final sub = await subs.subscribe('owner', subscribeParams());
        final o = outbox();
        final e = await complete();
        await o.enqueue(e);
        final ev = rx.events.single;
        final call = rx.calls.last;
        expect(call.headers['webhook-id'], ev['eventId']);
        expect(ev['eventId'], eventIdFor(e.id));
        expect(call.headers['X-MCP-Subscription-Id'], sub['id']);
        expect(ev['name'], executionCompleted);
        expect(
          (ev['data'] as Map).keys,
          unorderedEquals([
            'event_id',
            'project_id',
            'execution_id',
            'completed_at',
            'final_state',
            'evidence',
          ]),
        );
        expect(utf8.decode(call.body), isNot(contains('MODE=edit')));
        final d =
            (o.read(eventIdFor(e.id))!['deliveries'] as Map)[sub['id']] as Map;
        expect(
          [d['state'], d['last_status'], d['attempts']],
          ['delivered', 200, 1],
        );
        // Tampering breaks the signature (what a receiver rejects).
        expect(verifies(secret, call.headers, [...call.body, 32]), isFalse);
        final otherKey = 'whsec_${base64.encode(List<int>.filled(32, 9))}';
        expect(verifies(otherKey, call.headers, call.body), isFalse);
      },
    );

    test('retries keep the event id with fresh timestamps; no retry on '
        '410 (subscription gone) or 413', () async {
      await subs.subscribe('owner', subscribeParams());
      final o = outbox();
      rx.statuses = [500, 503];
      final e = await complete();
      await o.enqueue(e);
      for (var i = 0; i < 40 && rx.events.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(rx.events.map((x) => x['eventId']).toSet(), {eventIdFor(e.id)});
      expect(rx.events, hasLength(3));
      final d =
          (o.read(eventIdFor(e.id))!['deliveries'] as Map).values.single as Map;
      expect([d['state'], d['attempts']], ['delivered', 3]);

      rx.statuses = [410];
      final e2 = await complete();
      await o.enqueue(e2);
      final g =
          (o.read(eventIdFor(e2.id))!['deliveries'] as Map).values.single
              as Map;
      expect([g['state'], g['attempts']], ['failed', 1]);
      expect(subs.activeFor('demo'), isEmpty, reason: '410 ends it');
    });

    test(
      'a persistent completion trigger stays enabled after matches and after a permanent (413) failure',
      () async {
        await subs.subscribe('owner', subscribeParams());
        final o = outbox();
        rx.statuses = [413];
        final first = await complete();
        await o.enqueue(first);
        final failed =
            (o.read(eventIdFor(first.id))!['deliveries'] as Map).values.single
                as Map;
        expect(
          [failed['state'], failed['attempts']],
          ['failed', 1],
          reason: 'that one event failed visibly',
        );
        expect(
          subs.activeFor('demo'),
          hasLength(1),
          reason: 'a failed event never disables the trigger',
        );
        final second = await complete();
        await o.enqueue(second);
        final sent =
            (o.read(eventIdFor(second.id))!['deliveries'] as Map).values.single
                as Map;
        expect(
          sent['state'],
          'delivered',
          reason:
              'the next matching completion is delivered on the same subscription',
        );
        expect(
          subs.activeFor('demo'),
          hasLength(1),
          reason: 'a match does not consume it either',
        );
        expect(subs.summary().single['state'], 'active');
      },
    );

    test(
      'owner retry preserves attempts and identity, survives restart, rejects receipts and permanent failures',
      () async {
        final sub = await subs.subscribe('owner', subscribeParams());
        final id = sub['id'] as String;
        rx.eventStatus = 503;
        final o = outbox(backoff: const [Duration.zero]);
        final e = await complete();
        final event = eventIdFor(e.id);
        await o.enqueue(e);
        expect(
          ((o.read(event)!['deliveries'] as Map)[id] as Map)['state'],
          'failed',
        );
        now = now.add(const Duration(days: 8));
        expect(
          () => o.retry(event, id),
          throwsStateError,
          reason: 'expired subscription cannot retry',
        );
        final renewed = await subs.subscribe('owner', subscribeParams());
        expect(renewed['id'], id);
        rx.eventStatus = 200;
        o.retry(event, id);
        expect(
          () => o.retry(event, id),
          throwsStateError,
          reason: 'duplicate click cannot queue another round',
        );
        o.dispose();
        final restarted = outbox();
        addTearDown(restarted.dispose);
        restarted.start();
        for (var i = 0; i < 40 && rx.events.length < 2; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        final delivery =
            (restarted.read(event)!['deliveries'] as Map)[id] as Map;
        expect(delivery['state'], 'delivered');
        expect(delivery['attempts'], 2);
        expect(delivery['retry_round'], 1);
        expect(rx.events.map((x) => x['eventId']).toSet(), {event});
        expect(subs.all(), hasLength(1));
        expect(() => restarted.retry(event, id), throwsStateError);
        rx.eventStatus = 413;
        final second = await complete();
        await restarted.enqueue(second);
        expect(
          () => restarted.retry(eventIdFor(second.id), id),
          throwsStateError,
        );
        expect(o.read('../subscriptions'), isNull);
      },
    );

    test('a continuation event follows a recorded review: its own id, the '
        'completion\'s evidence, sent once', () async {
      await subs.subscribe('owner', subscribeParams());
      final o = outbox();
      final e = await complete();
      await o.enqueue(e);
      await o.enqueueContinuation(e);
      await o.enqueueContinuation(e); // A repeated review signal.
      expect(rx.events.map((x) => x['eventId']), [
        eventIdFor(e.id),
        continuationEventIdFor(e.id),
      ]);
      final data = rx.events.last['data'] as Map;
      expect(data['event_id'], continuationEventIdFor(e.id));
      expect(data['execution_id'], e.id);
      expect((data['evidence'] as Map)['event_id'], eventIdFor(e.id));
      expect(o.read(continuationEventIdFor(e.id))!['kind'], 'continuation');
    });

    test('duplicates send once; a restart resumes; filters, unsubscribe '
        'and expiry are honoured', () async {
      await subs.subscribe('owner', subscribeParams());
      final o = outbox();
      final e = await complete();
      await o.enqueue(e);
      await o.enqueue(e); // A duplicate completion signal.
      expect(rx.events, hasLength(1));

      // A failing receiver, then a bridge restart: the new outbox resumes.
      rx.statuses = [500];
      final e2 = await complete();
      await outbox(
        backoff: const [Duration(hours: 1), Duration.zero],
      ).enqueue(e2);
      expect(rx.events, hasLength(2));
      now = now.add(const Duration(hours: 2));
      outbox().start();
      for (var i = 0; i < 40 && rx.events.length < 3; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(rx.events, hasLength(3));
      expect(rx.events.last['eventId'], eventIdFor(e2.id));

      // Unsubscribed: nothing more is sent.
      subs.unsubscribe('owner', subscribeParams());
      final e3 = await complete();
      await o.enqueue(e3);
      expect(rx.events, hasLength(3));
    });
  });

  group('MCP 2026-07-28 over HTTP', () {
    late BridgeHttpServer server;
    late HttpClient client;

    setUp(() async {
      server = BridgeHttpServer(
        config: tp.config(auth: AuthMode.none),
        mcp: McpProtocol(BridgeTools(tp.config(), manager), events: subs),
      );
      await server.start();
      client = HttpClient();
    });
    tearDown(() async {
      client.close(force: true);
      await server.close();
    });

    Future<(int, Map)> post(
      Map<String, Object?> body, {
      Map<String, String>? headers,
    }) async {
      final req = await client.postUrl(
        Uri.parse('http://127.0.0.1:${server.port}/mcp'),
      );
      req.headers.contentType = ContentType.json;
      (headers ??
              {
                'MCP-Protocol-Version': '2026-07-28',
                'Mcp-Method': '${body['method']}',
                if (body['method'] == 'tools/call')
                  'Mcp-Name': '${(body['params'] as Map)['name']}',
              })
          .forEach(req.headers.set);
      req.write(jsonEncode(body));
      final res = await req.close();
      return (
        res.statusCode,
        jsonDecode(await res.transform(utf8.decoder).join()) as Map,
      );
    }

    Map<String, Object?> rpc(String method, [Map<String, Object?>? params]) => {
      'jsonrpc': '2.0',
      'id': 1,
      'method': method,
      'params': {
        ...?params,
        '_meta': {
          'io.modelcontextprotocol/protocolVersion': '2026-07-28',
          'io.modelcontextprotocol/clientInfo': {
            'name': 'test',
            'version': '1',
          },
          'io.modelcontextprotocol/clientCapabilities': {},
        },
      },
    };

    test(
      'server/discover advertises events; events/list; tools stay',
      () async {
        final (s, d) = await post(rpc('server/discover'));
        expect(s, 200);
        final r = d['result'] as Map;
        expect(r['resultType'], 'complete');
        expect(r['supportedVersions'], ['2026-07-28']);
        expect(
          (r['capabilities'] as Map).keys,
          containsAll(['tools', 'events']),
        );
        final (_, l) = await post(rpc('events/list'));
        // The completion event plus the supported stopping-point events, each advertised with its schema.
        final listed = ((l['result'] as Map)['events'] as List).cast<Map>();
        expect(listed.map((e) => e['name']), allEventNames);
        final ev = listed.first;
        expect(ev['name'], executionCompleted);
        expect(ev['delivery'], ['webhook']);
        final (_, t) = await post(rpc('tools/list'));
        expect((t['result'] as Map)['cacheScope'], 'private');
        expect(((t['result'] as Map)['tools'] as List), isNotEmpty);
        final (cs, c) = await post(
          rpc('tools/call', {
            'name': 'get_automation_status',
            'arguments': {'project_id': 'demo'},
          }),
        );
        expect(cs, 200);
        expect((c['result'] as Map)['resultType'], 'complete');
      },
    );

    test('subscribe over the endpoint, then a mismatch, an unknown method '
        'and an unsupported version are modern errors', () async {
      final (s, d) = await post(rpc('events/subscribe', subscribeParams()));
      expect(s, 200, reason: '$d');
      expect((d['result'] as Map)['id'], startsWith('sub_'));
      final (m, mm) = await post(
        rpc('tools/call', {'name': 'get_automation_status', 'arguments': {}}),
        headers: {
          'MCP-Protocol-Version': '2026-07-28',
          'Mcp-Method': 'tools/call',
          'Mcp-Name': 'run_claude_task',
        },
      );
      expect([m, (mm['error'] as Map)['code']], [400, -32020]);
      final (n, nn) = await post(
        rpc('tools/list'),
        headers: {'MCP-Protocol-Version': '2026-07-28'},
      );
      expect([n, (nn['error'] as Map)['code']], [400, -32020]);
      final (u, uu) = await post(rpc('nope/method'));
      expect([u, (uu['error'] as Map)['code']], [404, -32601]);
      final (v, vv) = await post(
        rpc('server/discover'),
        headers: {
          'MCP-Protocol-Version': '2099-01-01',
          'Mcp-Method': 'server/discover',
        },
      );
      expect([v, (vv['error'] as Map)['code']], [400, -32022]);
      expect(
        ((vv['error'] as Map)['data'] as Map)['supported'],
        contains('2026-07-28'),
      );
    });

    test('events/list and failed subscribes are logged without the callback '
        'URL or secret', () async {
      final seen = <(String, Map<String, Object?>)>[];
      final protocol = McpProtocol(
        BridgeTools(tp.config(), manager),
        events: subs,
      )..observer = (kind, data) => seen.add((kind, data));
      await protocol.handle(rpc('events/list'));
      rx.echo = (c) => 'wrong';
      final failed = await protocol.handle(
        rpc('events/subscribe', subscribeParams()),
      );
      expect((failed!['error'] as Map)['code'], callbackEndpointError);
      expect(seen.map((s) => s.$1), ['events_list', 'events_error']);
      expect(seen.last.$2, {
        'method': 'events/subscribe',
        'code': callbackEndpointError,
        'reason': 'challenge_failed',
      });
      expect(
        jsonEncode(seen.map((s) => s.$2).toList()),
        isNot(contains('whsec_')),
      );
      expect(
        jsonEncode(seen.map((s) => s.$2).toList()),
        isNot(contains('receiver')),
      );
    });

    test('legacy clients are unchanged (initialize, 2025-11-25)', () async {
      final (s, d) = await post(
        {
          'jsonrpc': '2.0',
          'id': 1,
          'method': 'initialize',
          'params': {
            'protocolVersion': '2025-11-25',
            'clientInfo': {'name': 'x'},
          },
        },
        headers: {'MCP-Protocol-Version': '2025-11-25'},
      );
      expect(s, 200);
      expect((d['result'] as Map)['protocolVersion'], '2025-11-25');
    });
  });
}
