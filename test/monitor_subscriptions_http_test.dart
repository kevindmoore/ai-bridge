import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_subscriptions.dart';
import 'package:test/test.dart';

import 'support.dart';

/// The owner API for subscriptions and event history, over real HTTP in
/// isolated state. Authentication is the caller's: `owner` is what the
/// Monitor routes pass after verifying the session.
void main() {
  late TestProject tp;
  late ExecutionManager manager;
  late MonitorService service;
  late McpEventSubscriptions subs;
  late HttpServer http;
  late HttpClient client;
  var owner = true;
  const key = 'whsec_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=';

  Future<WebhookResponse> send(Uri u, Map<String, String> h, List<int> b) async {
    final j = jsonDecode(utf8.decode(b)) as Map;
    return (
      status: 200,
      body: jsonEncode({'challenge': j['challenge']}),
      error: null,
    );
  }

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath);
    Directory(config.stateDir).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    service = MonitorService(manager, health: () => {});
    subs = McpEventSubscriptions(
      config.stateDir,
      projectIds: () => ['demo'],
      send: send,
    );
    service.mcpSubscriptions = subs;
    service.subscriptionRegistry = SubscriptionRegistry(
      config.stateDir,
      subscriptions: subs,
      outbox: null,
      projectIds: () => ['demo'],
    );
    final api = MonitorSubscriptions(service);
    http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    http.listen((req) {
      final parts = req.uri.pathSegments.skip(2).toList();
      api.handle(req, parts, owner: owner);
    });
    client = HttpClient();
    owner = true;
  });
  tearDown(() async {
    client.close(force: true);
    await http.close(force: true);
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  Future<(int, Map)> call(
    String method,
    String path, {
    Map? body,
    String? action = 'subscriptions',
  }) async {
    final req = await client.openUrl(
      method,
      Uri.parse('http://127.0.0.1:${http.port}/monitor/api/subscriptions$path'),
    );
    if (action != null) req.headers.set('x-bridge-monitor-action', action);
    if (body != null) req.add(utf8.encode(jsonEncode(body)));
    final res = await req.close();
    return (
      res.statusCode,
      jsonDecode(await utf8.decoder.bind(res).join()) as Map,
    );
  }

  Future<String> chatgpt() async =>
      (await subs.subscribe('p', {
            'name': executionCompleted,
            'arguments': {'project_id': 'demo'},
            'delivery': {'mode': 'webhook', 'url': 'https://c.example.com/a', 'secret': key},
          }))['id']
          as String;

  test('reads need no owner; every change needs the authenticated owner and the action header', () async {
    final id = await chatgpt();
    owner = false;
    final (s, list) = await call('GET', '');
    expect(s, 200);
    expect(list['owner'], false);
    expect((list['subscriptions'] as List), hasLength(1));
    final (denied, e) = await call('POST', '/rename', body: {'id': id, 'name': 'x'});
    expect(denied, 403);
    expect(e['error'], 'owner_authentication_required');
    owner = true;
    final (noHeader, _) = await call('POST', '/rename', body: {'id': id, 'name': 'x'}, action: null);
    expect(noHeader, 400);
    final (ok, _) = await call('POST', '/rename', body: {'id': id, 'name': 'Work chat'});
    expect(ok, 200);
    final named = ((await call('GET', '')).$2['subscriptions'] as List).single as Map;
    expect(named['name'], 'Work chat');
  });

  test('create, disable, destination refusal and stale revision map to clear statuses', () async {
    final (c, made) = await call('POST', '/create', body: {
      'name': 'Relay', 'project': 'demo', 'events': [executionCompleted], 'url': 'https://r.example.com/h',
    });
    expect(c, 200);
    final id = made['id'] as String;
    final cg = await chatgpt();
    final (d, dr) = await call('POST', '/destination', body: {'id': cg, 'url': 'https://x.example.com/'});
    expect(d, 409);
    expect(dr['code'], 'platform_unsupported');
    final (t, _) = await call('POST', '/enabled', body: {'id': id, 'enabled': false});
    expect(t, 200);
    final (st, sr) = await call('POST', '/rename', body: {'id': id, 'name': 'Again', 'revision': 'old'});
    expect(st, 409);
    expect(sr['code'], 'stale');
    final (bad, _) = await call('POST', '/create', body: {'name': '', 'project': 'demo', 'events': [executionCompleted], 'url': 'https://r.example.com/h'});
    expect(bad, 400);
  });

  test('bulk delete needs the exact count; the scope is enforced on the server', () async {
    final a = await chatgpt();
    final (list) = (await call('GET', '')).$2['subscriptions'] as List;
    final rev = (list.single as Map)['revision'];
    final target = [{'id': a, 'revision': rev}];
    final (m, _) = await call('POST', '/delete', body: {'targets': target, 'scope': {'kind': 'project', 'project': 'demo'}, 'confirm': 'delete 2'});
    expect(m, 400, reason: 'the count shown must match');
    expect((((await call('GET', '')).$2['subscriptions']) as List), hasLength(1));
    final (outside, o) = await call('POST', '/delete', body: {'targets': target, 'scope': {'kind': 'project', 'project': 'elsewhere'}, 'confirm': 'delete 1'});
    expect(outside, 200);
    expect(((o['results'] as List).single as Map)['code'], 'outside_scope');
    final (ok, r) = await call('POST', '/delete', body: {'targets': target, 'scope': {'kind': 'project', 'project': 'demo'}, 'confirm': 'delete 1'});
    expect(ok, 200);
    expect(r['removed'], 1);
  });

  test('history separates delivery, receipt, review, assignment, successor and owner report', () async {
    final id = await chatgpt();
    final e = manager.start('demo', 'Do it. MODE=edit now.', allowRepeat: true);
    await manager.waitFor(e.id, const Duration(seconds: 30));
    final dir = Directory('${tp.stateDir}/mcp_events/deliveries')..createSync(recursive: true);
    File('${dir.path}/evt-${e.id}.json').writeAsStringSync(jsonEncode({
      'event_id': 'evt-${e.id}', 'execution_id': e.id, 'project_id': 'demo',
      'queued_at': DateTime.now().toUtc().toIso8601String(),
      'deliveries': {id: {'state': 'delivered', 'attempts': 2, 'delivered_at': DateTime.now().toUtc().toIso8601String(), 'last_status': 200}},
    }));
    final (s, h) = await call('GET', '/history?project=demo');
    expect(s, 200);
    final ev = (h['events'] as List).single as Map;
    final stages = ev['stages'] as Map;
    expect((stages['event_delivery'] as Map)['state'], 'delivered');
    expect((stages['conversation_receipt'] as Map)['state'], 'unknown',
        reason: 'receipt and push stay unknown');
    expect((stages['review'] as Map)['state'], 'not_reviewed');
    expect((stages['next_assignment'] as Map)['state'], 'none_recorded');
    expect((stages['successor'] as Map)['state'], 'none');
    expect((stages['owner_report'] as Map)['state'], 'none');
    expect(ev['completed_at'], isNotNull);
    expect(ev['published_at'], isNotNull);
    expect((ev['deliveries'] as List).single, containsPair('attempts', 2));
    // Clearing display history hides the event but changes nothing else.
    final (c, cr) = await call('POST', '/clear-history', body: {'project': 'demo', 'confirm': 'clear-history'});
    expect(c, 200);
    expect(cr['deleted'], 0);
    expect(((await call('GET', '/history')).$2['events'] as List), isEmpty);
    expect(((await call('GET', '/history?include_cleared=1')).$2['events'] as List), hasLength(1));
    expect(manager.get(e.id), isNotNull);
  });

  test('only the owner subscription actions are open to a verified remote owner', () {
    for (final a in ['create', 'rename', 'enabled', 'conversation', 'destination', 'delete', 'clear-history']) {
      expect(MonitorSubscriptions.isRemoteAction('POST', '/monitor/api/subscriptions/$a'), isTrue, reason: a);
    }
    expect(MonitorSubscriptions.isRemoteAction('GET', '/monitor/api/subscriptions/delete'), isFalse);
    expect(MonitorSubscriptions.isRemoteAction('POST', '/monitor/api/subscriptions/../approvals/x'), isFalse);
    expect(MonitorSubscriptions.isRemoteAction('POST', '/monitor/api/subscriptions/other'), isFalse);
  });
}
