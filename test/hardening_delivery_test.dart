import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late McpEventSubscriptions subscriptions;
  late McpEventOutbox outbox;
  late String subscription;
  var status = 503;
  var deliveries = 0;
  setUp(() async {
    h = await Harness.create();
    status = 503;
    deliveries = 0;
    subscriptions = McpEventSubscriptions(
      h.config.stateDir,
      projectIds: () => ['demo', 'other'],
      send: (_, _, bytes) async {
        final body = jsonDecode(utf8.decode(bytes)) as Map;
        return (
          status: 200,
          body: jsonEncode({'challenge': body['challenge']}),
          error: null,
        );
      },
    );
    final sub = await subscriptions.subscribe('fixture-owner', {
      'name': executionCompleted,
      'arguments': {'project_id': 'demo'},
      'delivery': {
        'mode': 'webhook',
        'url': 'https://receiver.example.com/callback',
        'secret': 'whsec_${base64.encode(List<int>.filled(32, 1))}',
      },
    });
    subscription = sub['id'] as String;
    outbox = McpEventOutbox(
      h.config.stateDir,
      subscriptions: subscriptions,
      lookup: h.manager.get,
      backoff: const [Duration.zero],
      send: (_, _, _) async {
        deliveries++;
        return (status: status, body: '', error: null);
      },
    );
    h.monitor.mcpOutbox = outbox;
    h.monitor.completions = h.store;
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: legacyMonitorWebRoot,
      port: () => server.port,
    );
    await server.start();
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
    outbox.dispose();
    await h.shutdown();
    h.dispose();
  });

  Future<int> retry(
    String event, {
    String project = 'demo',
    bool header = true,
    String? origin,
  }) async {
    final req = await client.postUrl(
      Uri.parse(
        'http://127.0.0.1:${server.port}/monitor/api/projects/$project/events/$event/retry',
      ),
    );
    if (header) req.headers.set('X-Bridge-Monitor-Action', 'retry_event');
    if (origin != null) req.headers.set('Origin', origin);
    req.write(
      jsonEncode({'confirm': project, 'subscription_id': subscription}),
    );
    final res = await req.close();
    final body = await utf8.decoder.bind(res).join();
    expect(body, isNotEmpty);
    return res.statusCode;
  }

  test(
    'owner recovery rejects cross-origin, missing confirmation and cross-project; same event delivers once',
    () async {
      final e = await h.run('Complete a disposable delivery-recovery fixture.');
      await h.completion(e);
      await outbox.enqueue(e);
      final event = eventIdFor(e.id);
      expect(await retry(event, origin: 'https://evil.example'), 403);
      expect(await retry(event, header: false), 400);
      expect(await retry(event, project: 'other'), 409);
      expect(deliveries, 1);
      status = 200;
      expect(await retry(event), 200);
      expect(await retry(event), 409);
      for (var i = 0; i < 100 && deliveries < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(deliveries, 2);
      expect(h.manager.recent('demo'), hasLength(1));
      expect(subscriptions.all(), hasLength(1));
    },
  );

  test(
    'inactive subscriptions, reviewed, obsolete and cancelled events never resend',
    () async {
      final e = await h.run(
        'Complete an independent disposable review fixture.',
      );
      await h.completion(e);
      await outbox.enqueue(e);
      final event = eventIdFor(e.id);
      subscriptions.unsubscribe('fixture-owner', {
        'name': executionCompleted,
        'arguments': {'project_id': 'demo'},
        'delivery': {
          'mode': 'webhook',
          'url': 'https://receiver.example.com/callback',
        },
      });
      expect(await retry(event), 409);
      await h.call('set_review_status', {
        'execution_id': e.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'note': 'A fixture boundary check needs correction.',
        'open_issues': ['Correct the fixture boundary check.'],
      });
      expect(await retry(event), 409);
      final newer = await h.run(
        'Independent newer task in a disposable repository.',
      );
      await h.completion(newer);
      await outbox.enqueue(newer);
      expect(await retry(event), 409);
      newer.state = ExecutionState.cancelled;
      newer.save();
      expect(await retry(eventIdFor(newer.id)), 409);
      expect(deliveries, 1);
    },
  );
}
