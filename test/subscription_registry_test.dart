import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Owner-managed event subscriptions against isolated state and a simulated
/// receiver. Nothing here contacts ChatGPT or any real address.
final key = 'whsec_${base64.encode(List<int>.generate(32, (i) => i + 9))}';
const chatgptCallback = 'https://connectors.example.com/mcp-events/cb_aaa';
const chatgptCallbackB = 'https://connectors.example.com/mcp-events/cb_bbb';
const webhook = 'https://receiver.example.com/hook';

Map<String, Object?> subscribeParams(String project, String url) => {
  'name': executionCompleted,
  'arguments': {'project_id': project},
  'delivery': {'mode': 'webhook', 'url': url, 'secret': key},
  'cursor': null,
};

void main() {
  late TestProject tp;
  late ExecutionManager manager;
  late DateTime now;
  late McpEventSubscriptions subs;
  late SubscriptionRegistry reg;
  late McpEventOutbox outbox;
  late String stateDir;
  final sent = <Uri>[];
  var echoOk = true;

  Future<WebhookResponse> send(
    Uri url,
    Map<String, String> headers,
    List<int> body,
  ) async {
    sent.add(url);
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (!echoOk) return (status: 503, body: '', error: null);
    return j['type'] == 'verification'
        ? (
            status: 200,
            body: jsonEncode({'challenge': j['challenge']}),
            error: null,
          )
        : (status: 200, body: '', error: null);
  }

  SubscriptionRegistry build() {
    subs = McpEventSubscriptions(
      stateDir,
      projectIds: () => ['demo', 'other'],
      send: send,
      clock: () => now,
    );
    outbox = McpEventOutbox(
      stateDir,
      subscriptions: subs,
      lookup: manager.get,
      send: send,
      backoff: const [Duration.zero],
      clock: () => now,
    );
    return SubscriptionRegistry(
      stateDir,
      subscriptions: subs,
      outbox: outbox,
      projectIds: () => ['demo', 'other'],
    );
  }

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath);
    stateDir = config.stateDir;
    Directory(stateDir).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    now = DateTime.utc(2026, 11, 1, 12);
    sent.clear();
    echoOk = true;
    reg = build();
  });
  tearDown(() async {
    outbox.dispose();
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  List<Map> items() => (reg.list()['subscriptions'] as List).cast<Map>();
  Map item(String id) => items().firstWhere((i) => i['id'] == id);

  Future<String> chatgpt(String project, [String url = chatgptCallback]) async =>
      (await subs.subscribe('principal-1', subscribeParams(project, url)))['id']
          as String;

  void deliveryFile(String event, String project, String queued, Map d) {
    final dir = Directory('$stateDir/mcp_events/deliveries')
      ..createSync(recursive: true);
    File('${dir.path}/$event.json').writeAsStringSync(
      jsonEncode({
        'event_id': event,
        'execution_id': event.substring(4),
        'project_id': project,
        'queued_at': queued,
        'deliveries': d,
      }),
    );
  }

  group('listing', () {
    test('a ChatGPT subscription is identified, attributed and never leaks its callback or secret', () async {
      final id = await chatgpt('demo');
      final i = item(id);
      expect(i['managed_by'], 'chatgpt');
      expect(i['project_id'], 'demo');
      expect(i['events'], [executionCompleted]);
      expect(i['state'], 'enabled');
      expect(i['name'], 'ChatGPT Work · demo');
      final d = i['destination'] as Map;
      expect(d['status'], 'unknown', reason: 'ChatGPT never names the chat');
      expect(d['callback_verified'], isTrue);
      expect(d['open_chat_url'], isNull);
      expect(d['host'], 'connectors.example.com');
      final text = jsonEncode(reg.list());
      expect(text, isNot(contains('cb_aaa')));
      expect(text, isNot(contains(key)));
      expect((i['capabilities'] as Map)['change_destination'], isFalse);
    });

    test('expired and disconnected states are reported with reasons', () async {
      final a = await chatgpt('demo');
      final b = await chatgpt('other', chatgptCallbackB);
      now = now.add(const Duration(days: 8));
      expect(item(a)['state'], 'expired');
      subs.markGone(b);
      expect(item(b)['state'], 'disconnected');
      expect('${item(b)['state_reason']}', contains('410'));
      expect(
        () => reg.setEnabled(b, false, null),
        throwsA(isA<SubscriptionError>()),
        reason: 'a disconnected subscription cannot be paused',
      );
    });

    test('last delivery, outcome and a concise failure reason come from the delivery records', () async {
      final id = await chatgpt('demo');
      deliveryFile('evt-exec_20261101_100000_aaaaaa', 'demo', '2026-11-01T10:00:00Z', {
        id: {'state': 'delivered', 'attempts': 1, 'last_attempt_at': '2026-11-01T10:00:01Z', 'last_status': 200},
      });
      deliveryFile('evt-exec_20261101_110000_bbbbbb', 'demo', '2026-11-01T11:00:00Z', {
        id: {'state': 'failed', 'attempts': 8, 'last_attempt_at': '2026-11-01T11:30:00Z', 'last_error': 'network: TimeoutException'},
      });
      final last = item(id)['last_delivery'] as Map;
      expect(last['outcome'], 'failed');
      expect(last['reason'], 'Network timeout');
      expect(last['event_id'], 'evt-exec_20261101_110000_bbbbbb');
      expect(item(id)['delivery_counts'], containsPair('delivered', 1));
    });
  });

  group('routing provenance', () {
    test('every routing fact is kept apart and none is upgraded: callback, entered reference, verified metadata, acceptance, receipt, push', () async {
      final id = await chatgpt('demo');
      deliveryFile('evt-exec_20261101_100000_aaaaaa', 'demo', '2026-11-01T10:00:00Z', {
        id: {'state': 'delivered', 'attempts': 1, 'last_attempt_at': '2026-11-01T10:00:01Z', 'last_status': 200},
      });
      final r = item(id)['routing'] as Map;
      final callback = r['callback_endpoint'] as Map;
      expect(callback['provenance'], 'registered_by_chatgpt');
      expect(callback['host'], 'connectors.example.com');
      expect((r['owner_entered_reference'] as Map)['present'], false);
      expect((r['owner_entered_reference'] as Map)['provenance'], 'none');
      expect((r['verified_task_metadata'] as Map)['available'], false);
      expect((r['endpoint_acceptance'] as Map)['state'], 'delivered');
      expect((r['endpoint_acceptance'] as Map)['meaning'], contains('not receipt by a chat'));
      expect(r['chat_receipt'], 'unknown');
      expect(r['push_delivery'], 'unknown');
      expect((r['rebind'] as Map)['supported'], false);
      expect(jsonEncode(r), isNot(contains('cb_aaa')), reason: 'the callback address is never exposed');
      expect(jsonEncode(r), isNot(contains(key)));
    });

    test('an entered task and chat are descriptive only: they never rebind, never contact anything, and are labelled unverified', () async {
      final id = await chatgpt('demo');
      final before = sent.length;
      reg.setConversation(id, {
        'task_id': '6ae9650bf3808191bd91408ae4e15a66',
        'conversation_url': 'https://chatgpt.com/c/6ae96513-b1e8-83e8-8401-18943e067a0f',
      }, null);
      final r = item(id)['routing'] as Map;
      final entered = r['owner_entered_reference'] as Map;
      expect(entered['present'], true);
      expect(entered['task_id'], '6ae9650bf3808191bd91408ae4e15a66');
      expect(entered['conversation_id'], '6ae96513-b1e8-83e8-8401-18943e067a0f');
      expect(entered['provenance'], 'owner_entered_unverified');
      expect((r['verified_task_metadata'] as Map)['available'], false, reason: 'typing an id never verifies it');
      expect(subs.byId(id)!['url'], chatgptCallback, reason: 'routing untouched');
      expect(sent.length, before, reason: 'no challenge or post was sent to a chat page or anywhere else');
      final diagnostic = '${r['diagnostic']}';
      expect(diagnostic, contains('ChatGPT automation (task) ID: 6ae9650bf3808191bd91408ae4e15a66 (owner-entered, unverified'));
      expect(diagnostic, contains('known chat reference: 6ae96513-b1e8-83e8-8401-18943e067a0f (owner-entered, unverified)'));
      expect(diagnostic, contains('destination change: not supported by the platform'));
      expect(diagnostic, contains('chat receipt: unknown; push delivery: unknown'));
      expect(diagnostic, isNot(contains('cb_aaa')));
      expect((r['rebind'] as Map)['reason'], contains('does not rebind the ChatGPT task'));
      expect(
        () => reg.setConversation(id, {'task_id': 'not a task id!'}, null),
        throwsA(isA<SubscriptionError>()),
      );
      reg.setConversation(id, {}, null);
      expect(((item(id)['routing'] as Map)['owner_entered_reference'] as Map)['present'], false, reason: 'clearing works');
    });

    test('a ChatGPT conversation address is refused as a receiver before any signed challenge is sent', () async {
      final id = await chatgpt('demo');
      final before = sent.length;
      for (final url in ['https://chatgpt.com/c/6ae96513-b1e8-83e8-8401-18943e067a0f', 'https://chat.openai.com/c/6ae96513-b1e8-83e8-8401-18943e067a0f', 'https://www.chatgpt.com/g/x']) {
        await expectLater(reg.create(name: 'Chat', project: 'demo', events: [executionCompleted], url: url), throwsA(isA<SubscriptionError>().having((e) => e.message, 'message', contains('not a webhook receiver'))));
        await expectLater(reg.changeDestination(id, url, null), throwsA(isA<SubscriptionError>()));
      }
      expect(sent.length, before, reason: 'no challenge or request went to a chat page');
    });

    test('a rename never rebinds, and a Bridge webhook is the only destination that can be re-pointed', () async {
      final id = await chatgpt('demo');
      reg.rename(id, 'Renamed to the V4 chat', null);
      expect(subs.byId(id)!['url'], chatgptCallback);
      expect(((item(id)['routing'] as Map)['rebind'] as Map)['supported'], false);
      final w = await reg.create(name: 'Hook', project: 'demo', events: [executionCompleted], url: webhook);
      final created = items().firstWhere((i) => i['managed_by'] == 'bridge');
      expect(((created['routing'] as Map)['rebind'] as Map)['supported'], true);
      expect(w['id'], created['id']);
    });
  });

  group('platform boundary', () {
    test('ChatGPT destination reassignment is refused, never faked', () async {
      final id = await chatgpt('demo');
      await expectLater(
        reg.changeDestination(id, 'https://other.example.com/x', null),
        throwsA(
          isA<SubscriptionError>().having((e) => e.code, 'code', 'platform_unsupported'),
        ),
      );
      expect(sent.where((u) => u.host == 'other.example.com'), isEmpty);
      expect(subs.byId(id)!['url'], chatgptCallback);
    });

    test('the boundary text names what ChatGPT must do', () {
      final p = SubscriptionRegistry.platformBoundary['chatgpt'] as Map;
      expect(p['create'], isFalse);
      expect(p['reassign_destination'], isFalse);
      expect(p['notification_acknowledgement'], isFalse);
      expect((p['owner_flow'] as List), isNotEmpty);
    });

    test('an owner-entered conversation is descriptive and validated', () async {
      final id = await chatgpt('demo');
      reg.setConversation(id, {
        'conversation_name': 'Acme App Work',
        'conversation_url': 'https://chatgpt.com/c/68f0c0de-1234-4abc-9def-0123456789ab',
      }, null);
      final d = item(id)['destination'] as Map;
      expect(d['status'], 'owner_entered');
      expect(d['conversation_id'], '68f0c0de-1234-4abc-9def-0123456789ab');
      expect(d['open_chat_url'], startsWith('https://chatgpt.com/c/'));
      expect(subs.byId(id)!['url'], chatgptCallback, reason: 'routing untouched');
      expect(
        () => reg.setConversation(id, {'conversation_url': 'https://evil.example.com/c/12345678'}, null),
        throwsA(isA<SubscriptionError>()),
      );
      expect(
        () => reg.setConversation(id, {
          'conversation_id': '11111111-aaaa',
          'conversation_url': 'https://chatgpt.com/c/68f0c0de-1234-4abc-9def-0123456789ab',
        }, null),
        throwsA(isA<SubscriptionError>()),
        reason: 'mismatched id and address',
      );
    });
  });

  group('Bridge-managed subscriptions', () {
    test('create verifies the receiver first, shows the secret once and persists across restart', () async {
      final r = await reg.create(
        name: 'Phone relay',
        project: 'demo',
        events: [executionCompleted],
        url: webhook,
      );
      expect(sent.map((u) => '$u'), contains(webhook), reason: 'challenge sent');
      expect('${r['signing_secret']}', startsWith('whsec_'));
      final id = r['id'] as String;
      expect(item(id)['managed_by'], 'bridge');
      expect(item(id)['name'], 'Phone relay');
      expect(item(id)['expires_at'], isNull);
      expect(jsonEncode(reg.list()), isNot(contains(r['signing_secret'] as String)));
      final again = build(); // simulated restart
      final back = (again.list()['subscriptions'] as List).cast<Map>().single;
      expect(back['id'], id);
      expect(back['name'], 'Phone relay');
      expect(subs.activeFor('demo').map((s) => s['id']), contains(id));
    });

    test('a receiver that fails the challenge creates nothing', () async {
      echoOk = false;
      await expectLater(
        reg.create(name: 'x', project: 'demo', events: [executionCompleted], url: webhook),
        throwsA(isA<SubscriptionError>().having((e) => e.code, 'code', 'callback_failed')),
      );
      expect(items(), isEmpty);
    });

    test('validation: project, events, address, name and exact duplicate', () async {
      for (final bad in [
        {'name': '', 'project': 'demo', 'events': [executionCompleted], 'url': webhook},
        {'name': 'a', 'project': 'nope', 'events': [executionCompleted], 'url': webhook},
        {'name': 'a', 'project': 'demo', 'events': ['other.event'], 'url': webhook},
        {'name': 'a', 'project': 'demo', 'events': <String>[], 'url': webhook},
        {'name': 'a', 'project': 'demo', 'events': [executionCompleted], 'url': 'http://insecure.example.com/h'},
      ]) {
        await expectLater(
          reg.create(name: bad['name'], project: bad['project'], events: bad['events'], url: bad['url']),
          throwsA(isA<SubscriptionError>()),
          reason: '$bad',
        );
      }
      await reg.create(name: 'a', project: 'demo', events: [executionCompleted], url: webhook);
      await expectLater(
        reg.create(name: 'b', project: 'demo', events: [executionCompleted], url: webhook),
        throwsA(isA<SubscriptionError>().having((e) => e.code, 'code', 'duplicate')),
      );
    });

    test('destination change re-verifies and a failure leaves the old one', () async {
      final r = await reg.create(name: 'a', project: 'demo', events: [executionCompleted], url: webhook);
      final id = r['id'] as String;
      echoOk = false;
      await expectLater(
        reg.changeDestination(id, 'https://new.example.com/h', null),
        throwsA(isA<SubscriptionError>().having((e) => e.code, 'code', 'callback_failed')),
      );
      expect(subs.byId(id)!['url'], webhook);
      echoOk = true;
      await reg.changeDestination(id, 'https://new.example.com/h', null);
      expect(subs.byId(id)!['url'], 'https://new.example.com/h');
      expect((item(id)['destination'] as Map)['host'], 'new.example.com');
    });
  });

  group('lifecycle', () {
    test('rename and pause survive a ChatGPT refresh and a restart', () async {
      final id = await chatgpt('demo');
      reg.rename(id, '  V4   Work chat ', null);
      reg.setEnabled(id, false, null);
      expect(item(id)['state'], 'disabled');
      expect(subs.activeFor('demo'), isEmpty);
      await chatgpt('demo'); // ChatGPT refreshes the same subscription
      expect(subs.activeFor('demo'), isEmpty, reason: 'a refresh never resumes it');
      final again = build();
      final i = (again.list()['subscriptions'] as List).cast<Map>().single;
      expect(i['name'], 'V4 Work chat');
      expect(i['state'], 'disabled');
      again.setEnabled(id, true, null);
      expect(subs.activeFor('demo').map((s) => s['id']), [id]);
      expect(subs.summary().single['state'], 'active');
    });

    test('a paused subscription is not sent to and the event says why', () async {
      final id = await chatgpt('demo');
      reg.setEnabled(id, false, null);
      sent.clear();
      final e = manager.start('demo', 'Do it. MODE=edit now.', allowRepeat: true);
      await manager.waitFor(e.id, const Duration(seconds: 30));
      await outbox.enqueue(manager.get(e.id)!);
      expect(sent, isEmpty);
      final r = outbox.read('evt-${e.id}');
      expect(r == null || ((r['deliveries'] as Map)[id] == null), isTrue,
          reason: 'a paused subscription is not enqueued at all');
    });

    test('stale revisions are refused for every change', () async {
      final id = await chatgpt('demo');
      final rev = item(id)['revision'] as String;
      reg.rename(id, 'First', rev);
      for (final act in <void Function()>[
        () => reg.rename(id, 'Second', rev),
        () => reg.setEnabled(id, false, rev),
        () => reg.setConversation(id, {'conversation_name': 'x'}, rev),
      ]) {
        expect(act, throwsA(isA<SubscriptionError>().having((e) => e.code, 'code', 'stale')));
      }
      expect(item(id)['name'], 'First');
    });
  });

  group('duplicates', () {
    test('same project, events and callback are the same destination; names alone never match', () async {
      final a = await chatgpt('demo');
      final b = (await reg.create(name: 'x', project: 'demo', events: [executionCompleted], url: chatgptCallback))['id'] as String;
      expect(item(a)['duplicate_kind'], 'same_destination');
      expect(item(b)['duplicate_kind'], 'same_destination');
      final c = await chatgpt('demo', chatgptCallbackB);
      expect(((item(c)['duplicates']) as List).map((d) => (d as Map)['kind']), everyElement('same_project_events'));
      // The same display name in another project is not a duplicate.
      final d = await chatgpt('other');
      reg.rename(d, 'ChatGPT Work · demo', null);
      expect(item(d)['duplicates'], isEmpty);
    });

    test('an owner-entered shared conversation id makes two callbacks the same destination', () async {
      final a = await chatgpt('demo');
      final b = await chatgpt('demo', chatgptCallbackB);
      for (final id in [a, b]) {
        reg.setConversation(id, {'conversation_id': '68f0c0de-1234-4abc'}, null);
      }
      expect(item(a)['duplicate_kind'], 'same_destination');
    });

    test('a disconnected subscription is not a duplicate of a live one', () async {
      final a = await chatgpt('demo');
      final b = await chatgpt('demo', chatgptCallbackB);
      subs.markGone(b);
      expect(item(a)['duplicates'], isEmpty);
    });
  });

  group('deletion', () {
    test('project scope refuses ids from another project and a partial failure reports each item', () async {
      final demo = await chatgpt('demo');
      final other = await chatgpt('other', chatgptCallbackB);
      final bridge = (await reg.create(name: 'b', project: 'demo', events: [executionCompleted], url: webhook))['id'] as String;
      final result = reg.deleteMany(
        [
          (id: demo, revision: item(demo)['revision'] as String),
          (id: other, revision: item(other)['revision'] as String),
          (id: 'sub_missing', revision: null),
          (id: bridge, revision: 'stale-revision'),
        ],
        scopeKind: 'project',
        scopeProject: 'demo',
      );
      final byId = {for (final r in result['results'] as List) (r as Map)['id']: r};
      expect(byId[demo]!['ok'], isTrue);
      expect(byId[demo]!['note'], contains('may subscribe again'));
      expect(byId[other]!['code'], 'outside_scope');
      expect(byId['sub_missing']!['code'], 'not_found');
      expect(byId[bridge]!['code'], 'stale');
      expect(result['removed'], 1);
      expect(result['failed'], 3);
      expect(items().map((i) => i['id']).toSet(), {other, bridge});
    });

    test('a removed ChatGPT subscription that subscribes again is flagged', () async {
      final id = await chatgpt('demo');
      reg.deleteMany([(id: id, revision: null)], scopeKind: 'selected');
      expect(items(), isEmpty);
      expect((reg.list()['removed'] as List).single, containsPair('id', id));
      now = now.add(const Duration(hours: 2));
      await subs.unsubscribe('principal-1', subscribeParams('demo', chatgptCallback)); // no-op tombstone path
      subs.remove(id);
      await chatgpt('demo');
      expect(item(id)['reappeared_after_removal'], isTrue);
    });

    test('deleting preserves delivery evidence', () async {
      final id = await chatgpt('demo');
      deliveryFile('evt-exec_20261101_100000_aaaaaa', 'demo', '2026-11-01T10:00:00Z', {
        id: {'state': 'delivered', 'attempts': 1},
      });
      reg.deleteMany([(id: id, revision: null)], scopeKind: 'all');
      expect(File('$stateDir/mcp_events/deliveries/evt-exec_20261101_100000_aaaaaa.json').existsSync(), isTrue);
    });

    test('untouched subscriptions are byte-identical after others are operated on', () async {
      final keep = await chatgpt('demo');
      final before = subs.byId(keep).toString();
      final other = await chatgpt('other', chatgptCallbackB);
      reg.rename(other, 'Renamed', null);
      reg.setEnabled(other, false, null);
      reg.deleteMany([(id: other, revision: null)], scopeKind: 'selected');
      expect(subs.byId(keep).toString(), before);
      expect(item(keep)['state'], 'enabled');
    });
  });

  group('event history', () {
    setUp(() {
      deliveryFile('evt-exec_20261101_100000_aaaaaa', 'demo', '2026-11-01T10:00:00Z', {'sub_1': {'state': 'delivered'}});
      deliveryFile('evt-exec_20261101_110000_bbbbbb', 'demo', '2026-11-01T11:00:00Z', {'sub_1': {'state': 'failed'}});
      deliveryFile('evt-exec_20261101_120000_cccccc', 'other', '2026-11-01T12:00:00Z', {'sub_2': {'state': 'pending'}});
    });

    test('newest first, filtered by project, subscription and delivery state', () {
      expect(reg.eventRecords().map((r) => r['project_id']), ['other', 'demo', 'demo']);
      expect(reg.eventRecords(project: 'demo'), hasLength(2));
      expect(reg.eventRecords(subscription: 'sub_2'), hasLength(1));
      expect(reg.eventRecords(deliveryState: 'failed').single['event_id'], 'evt-exec_20261101_110000_bbbbbb');
      expect(reg.eventRecords(limit: 1), hasLength(1));
      expect(reg.eventRecords(before: '2026-11-01T11:00:00Z').single['project_id'], 'demo');
    });

    test('clearing hides display history only and is scoped; nothing is deleted', () {
      final before = Directory('$stateDir/mcp_events/deliveries').listSync().length;
      final r = reg.clearHistory('demo');
      expect(r['deleted'], 0);
      expect(reg.eventRecords().map((e) => e['project_id']), ['other']);
      expect(reg.eventRecords(includeCleared: true), hasLength(3));
      expect(reg.eventRecords(includeCleared: true).where((e) => e['cleared'] == true), hasLength(2));
      expect(Directory('$stateDir/mcp_events/deliveries').listSync().length, before);
      // A later event shows again, and the clear marker survives restart.
      deliveryFile('evt-exec_20261101_130000_dddddd', 'demo', '2026-11-01T13:00:00Z', {'sub_1': {'state': 'delivered'}});
      expect(build().eventRecords(project: 'demo'), hasLength(1));
      now = DateTime.utc(2026, 11, 2);
      reg.clearHistory(null);
      expect(reg.eventRecords(), isEmpty);
    });

    test('clearing history leaves duplicate-successor protection intact', () async {
      final id = await chatgpt('demo');
      final e = manager.start('demo', 'Do it. MODE=edit now.', allowRepeat: true);
      await manager.waitFor(e.id, const Duration(seconds: 30));
      await outbox.enqueue(manager.get(e.id)!);
      final record = outbox.read('evt-${e.id}');
      expect(record, isNotNull);
      reg.clearHistory('demo');
      expect(outbox.read('evt-${e.id}'), equals(record),
          reason: 'the durable delivery record is the duplicate guard');
      sent.clear();
      await outbox.enqueue(manager.get(e.id)!);
      expect(sent, isEmpty, reason: 'a delivered event is never resent after clearing');
      expect(id, isNotEmpty);
    });
  });
}
