import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/mcp/subscription_registry.dart';
import 'package:test/test.dart';

import 'support.dart';

const _secret = 'whsec_AQIDBAUGBwgJCgsMDQ4PEBESExQVFhcYGRobHB0eHyA=';

/// Two ChatGPT conversations (automations) subscribe to the same project and event name. Each registration is its own
/// subscription with its own address; a request that names one never touches the other; a re-registration of the same
/// reviewer is never handed events it already received; history (including an owner's deletion) keeps what each entry was.
class _Receiver {
  final delivered = <(String, String)>[]; // (path, event id)
  var failFor = 0;
  Future<WebhookResponse> send(Uri url, Map<String, String> headers, List<int> body) async {
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (j['type'] == 'verification') return (status: 200, body: jsonEncode({'challenge': j['challenge']}), error: null);
    if (failFor > 0) {
      failFor--;
      return (status: 503, body: '', error: null);
    }
    delivered.add((url.path, '${j['eventId']}'));
    return (status: 200, body: '', error: null);
  }

  int count(String path, String id) => delivered.where((d) => d.$1 == path && d.$2 == id).length;
}

void main() {
  late TestProject tp;
  late _Receiver rx;
  late McpEventSubscriptions subs;
  late McpEventOutbox outbox;
  late SubscriptionRegistry registry;
  const pathA = '/webhook/mcp-events/chat-a';
  const pathB = '/webhook/mcp-events/chat-b';
  const pathA2 = '/webhook/mcp-events/chat-a-again';

  Map<String, Object?> args(String path, {String name = 'work.blocked', String project = 'demo'}) => {
    'name': name,
    'arguments': {'project_id': project},
    'delivery': {'mode': 'webhook', 'url': 'https://receiver.example.com$path', 'secret': _secret},
    'cursor': null,
  };

  McpEventOutbox newOutbox() => McpEventOutbox(
    tp.stateDir,
    subscriptions: subs,
    lookup: (_) => null,
    send: rx.send,
    backoff: const [Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20)],
  );

  String eid(String n) => 'evt-sp-blocked_test-${n.padLeft(12, '0')}-o1';

  Map<String, Object?> point(String id, {String name = 'work.blocked'}) => {
    'eventId': id,
    'name': name,
    'data': {'project_id': 'demo', 'execution_id': 'exec_x', 'kind': 'blocked_test'},
  };

  setUp(() {
    tp = TestProject.create();
    rx = _Receiver();
    subs = McpEventSubscriptions(tp.stateDir, projectIds: () => ['demo', 'other'], send: rx.send);
    outbox = newOutbox();
    registry = SubscriptionRegistry(tp.stateDir, subscriptions: subs, outbox: outbox, projectIds: () => ['demo', 'other']);
  });
  tearDown(() {
    outbox.dispose();
    tp.dispose();
  });

  Future<void> settle() => Future<void>.delayed(const Duration(milliseconds: 250));

  List<Map<String, Object?>> live(String name) => subs.activeFor('demo', name: name);

  test('two chats subscribe to the same project and event: both are live, distinct, and both receive it once', () async {
    await subs.subscribe('principal-1', args(pathA));
    await subs.subscribe('principal-1', args(pathB));
    expect(live('work.blocked'), hasLength(2));
    expect({for (final s in live('work.blocked')) s['url']}, hasLength(2));
    await outbox.enqueuePoint(point(eid('1')));
    await settle();
    expect(rx.count(pathA, eid('1')), 1);
    expect(rx.count(pathB, eid('1')), 1);
  });

  test('a scoped unsubscribe ends only the named subscription; the other chat keeps receiving', () async {
    await subs.subscribe('principal-1', args(pathA));
    await subs.subscribe('principal-1', args(pathB));
    await subs.subscribe('principal-1', args(pathA, name: 'work.ended'));
    subs.unsubscribe('principal-1', args(pathA));
    final all = subs.all();
    final a = all.firstWhere((s) => '${s['url']}'.endsWith(pathA) && s['name'] == 'work.blocked');
    expect(a['state'], 'unsubscribed');
    expect(a['ended_via'], 'events/unsubscribe');
    // The other chat's subscription to the same event, and the same chat's subscription to another event, are untouched.
    expect(all.firstWhere((s) => '${s['url']}'.endsWith(pathB))['state'], 'active');
    expect(all.firstWhere((s) => s['name'] == 'work.ended')['state'], 'active');
    await outbox.enqueuePoint(point(eid('2')));
    await settle();
    expect(rx.count(pathA, eid('2')), 0);
    expect(rx.count(pathB, eid('2')), 1);
    // Idempotent: repeating the unsubscribe changes nothing else.
    subs.unsubscribe('principal-1', args(pathA));
    expect(subs.all().where((s) => s['state'] == 'active'), hasLength(2));
  });

  test('reconnect: a re-registration of the same reviewer is not replayed events it already received; a new event is sent; another live chat still gets the current event', () async {
    await subs.subscribe('principal-1', args(pathA));
    await outbox.enqueuePoint(point(eid('a')));
    await settle();
    expect(rx.count(pathA, eid('a')), 1);
    subs.unsubscribe('principal-1', args(pathA));
    // The task is enabled again: a new registration with a new address.
    await subs.subscribe('principal-1', args(pathA2));
    await outbox.enqueuePoint(point(eid('a')));
    await settle();
    expect(rx.count(pathA2, eid('a')), 0, reason: 'already handled by the earlier registration: a replay');
    final record = outbox.read(eid('a'))!;
    final handled = (record['deliveries'] as Map).values.cast<Map>().where((d) => d['state'] == 'handled_by_predecessor');
    expect(handled, hasLength(1));
    expect(handled.single['reason'], contains('not sent again'));
    // A genuinely new event is delivered to the re-registration.
    await outbox.enqueuePoint(point(eid('b')));
    await settle();
    expect(rx.count(pathA2, eid('b')), 1);
    // Another live conversation subscribing later still receives the event current for it.
    await subs.subscribe('principal-1', args(pathB));
    await outbox.enqueuePoint(point(eid('b')));
    await settle();
    expect(rx.count(pathB, eid('b')), 1, reason: 'a second live destination is a different reviewer');
    expect(rx.count(pathA2, eid('b')), 1, reason: 'and the first is never sent it twice');
  });

  test('retry and duplicate ids: a refusing receiver is retried and accepts once; the same event id repeated adds nothing', () async {
    await subs.subscribe('principal-1', args(pathA));
    rx.failFor = 2;
    await outbox.enqueuePoint(point(eid('3')));
    for (var i = 0; i < 80 && rx.count(pathA, eid('3')) == 0; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(rx.count(pathA, eid('3')), 1);
    await Future.wait([for (var i = 0; i < 4; i++) outbox.enqueuePoint(point(eid('3')))]);
    await settle();
    expect(rx.count(pathA, eid('3')), 1, reason: 'duplicate registrations of one event id send nothing more');
    final d = ((outbox.read(eid('3'))!['deliveries'] as Map).values.single as Map);
    expect(d['state'], 'delivered');
    expect(d['attempts'], greaterThanOrEqualTo(3));
  });

  test('restart: a new outbox over the same state resends nothing and keeps the handled record', () async {
    await subs.subscribe('principal-1', args(pathA));
    await outbox.enqueuePoint(point(eid('4')));
    await settle();
    expect(rx.count(pathA, eid('4')), 1);
    outbox.dispose();
    subs = McpEventSubscriptions(tp.stateDir, projectIds: () => ['demo', 'other'], send: rx.send);
    outbox = newOutbox()..start();
    await outbox.enqueuePoint(point(eid('4')));
    await settle();
    expect(rx.count(pathA, eid('4')), 1);
    expect(live('work.blocked'), hasLength(1), reason: 'the subscription survived the restart');
  });

  test('history is preserved: deleting a disconnected entry keeps what it routed, never its address or secret; unrelated subscriptions stay', () async {
    await subs.subscribe('principal-1', args(pathA));
    await subs.subscribe('principal-1', args(pathB, name: 'work.ended'));
    subs.unsubscribe('principal-1', args(pathA));
    final id = subs.all().firstWhere((s) => s['state'] == 'unsubscribed')['id'] as String;
    final result = registry.deleteMany([(id: id, revision: null)], scopeKind: 'project', scopeProject: 'demo');
    expect(result['removed'], 1);
    final meta = jsonDecode(File('${tp.stateDir}/mcp_events/subscription_meta.json').readAsStringSync()) as Map;
    final tomb = (meta['removed'] as Map)[id] as Map;
    expect(tomb['event'], 'work.blocked');
    expect(tomb['state_before'], 'unsubscribed');
    expect(tomb['project_id'], 'demo');
    expect((tomb['destination'] as Map)['host'], 'receiver.example.com');
    expect(jsonEncode(tomb), isNot(contains(pathA)));
    expect(jsonEncode(tomb), isNot(contains(_secret)));
    expect(subs.all().where((s) => s['name'] == 'work.ended' && s['state'] == 'active'), hasLength(1));
  });
}
