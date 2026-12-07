import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// Authenticated ChatGPT access to the owner's waiting requests: list, enqueue and cancel through the same
/// RequestQueue (and so the same safeguards) as the Monitor. Queuing grants no execution, approval or
/// protected-operation authority, and an operation id is bound to the exact payload it first recorded.
void main() {
  late Harness h;
  const chat = {
    'authenticated': true,
    'principal': 'chat-owner',
    'oauth_client': 'test',
  };
  const monitorOwner = {
    'channel': 'monitor',
    'authenticated': true,
    'access': 'remote',
  };
  const said = 'Please queue this exact request for me.';

  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Future<ToolOutput> call(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = chat,
  }) => h.tools.call(name, {'project': 'demo', ...args}, caller: caller);

  Future<ToolOutput> enqueue(
    String title,
    String text,
    String id, {
    Map<String, Object?> caller = chat,
  }) => call('enqueue_request', {
    'title': title,
    'text': text,
    'request_id': id,
    'user_request': said,
  }, caller: caller);

  List<Map> entries() =>
      ((h.automation.read('demo')['queue'] as List?) ?? const []).cast<Map>();
  String record() =>
      File('${h.config.stateDir}/automation/demo.json').readAsStringSync();
  const body = 'Do exactly this work, keeping every detail of the request.';

  test('the three tools are exposed with the right read-only annotation', () {
    expect(
      ControlTools.names,
      containsAll([
        'list_queued_requests',
        'enqueue_request',
        'cancel_queued_request',
      ]),
    );
    final defs = ControlTools(h.automation).definitions(const {}, const []);
    Map def(String n) => defs.firstWhere((d) => d['name'] == n);
    expect(
      (def('list_queued_requests')['annotations'] as Map)['readOnlyHint'],
      isTrue,
    );
    expect(
      (def('enqueue_request')['annotations'] as Map)['readOnlyHint'],
      isFalse,
    );
    expect(
      (def('cancel_queued_request')['annotations'] as Map)['readOnlyHint'],
      isFalse,
    );
  });

  test(
    'chat enqueues once (retry with the same id), and the Monitor sees the same request',
    () async {
      final first = await enqueue('Chat queued request', body, 'chat-op-0001');
      final again = await enqueue('Chat queued request', body, 'chat-op-0001');
      expect(entries(), hasLength(1), reason: 'a retry records it once');
      expect(again.text, contains('already recorded'));
      expect(first.structured['state'], 'waiting');
      final listed = await call('list_queued_requests', {});
      expect(listed.structured['waiting_count'], 1);
      expect((listed.structured['waiting'] as List).single['queue_id'], isA<String>());
      // Exactly what the Monitor shows (same implementation).
      final view = h.automation.requests.view('demo');
      expect(
        [for (final r in view['waiting'] as List) (r as Map)['title']],
        ['Chat queued request'],
      );
      expect(entries().single['added_by'], containsPair('channel', 'chatgpt'));
    },
  );

  test(
    'the same operation id with different text is refused and changes nothing (connector and Monitor path)',
    () async {
      await enqueue('Original request', body, 'chat-op-0002');
      final before = record();
      await expectLater(
        enqueue(
          'Original request',
          '$body Plus something the owner never said.',
          'chat-op-0002',
        ),
        throwsA(predicate((e) => '$e'.contains('different request'))),
      );
      await expectLater(
        enqueue('A different title', body, 'chat-op-0002'),
        throwsA(predicate((e) => '$e'.contains('different request'))),
      );
      // The Monitor's owner-action path goes through the same store method.
      expect(
        () => h.automation.requests.enqueue(
          'demo',
          title: 'Original request',
          text: '$body edited',
          requestId: 'chat-op-0002',
          caller: monitorOwner,
        ),
        throwsA(isA<StateError>()),
      );
      expect(record(), before, reason: 'byte-identical');
      // The identical payload, from either channel, is still recognized.
      final same = h.automation.requests.enqueue(
        'demo',
        title: 'Original request',
        text: body,
        requestId: 'chat-op-0002',
        caller: monitorOwner,
      );
      expect(same['unchanged'], isTrue);
      expect(entries(), hasLength(1));
    },
  );

  test(
    'without an authenticated owner identity nothing is queued or cancelled; queuing never launches or approves',
    () async {
      await expectLater(
        enqueue('Unauthenticated one', body, 'chat-op-0003', caller: const {}),
        throwsA(anything),
      );
      expect(entries(), isEmpty);
      final recentBefore = h.manager.recent('demo').length;
      await enqueue('Authenticated one', body, 'chat-op-0004');
      expect(
        h.manager.recent('demo'),
        hasLength(recentBefore),
        reason: 'queuing launched nothing',
      );
      expect(h.manager.activeFor('demo'), isNull);
      expect(
        h.automation.read('demo')['planned'],
        isNull,
        reason: 'no proposal, so nothing to approve',
      );
      final out = await call('list_queued_requests', {});
      expect(out.text, isNotEmpty);
      final saved = entries().single;
      expect(saved.keys, isNot(contains('approval')));
      expect(saved.keys, isNot(contains('authorization')));
    },
  );

  test(
    'chat cancels exactly the named waiting request with its version; stale and repeated requests are safe',
    () async {
      final a = (await enqueue(
        'Alpha request',
        body,
        'chat-op-0005',
      )).structured;
      final b = (await enqueue(
        'Bravo request',
        body,
        'chat-op-0006',
      )).structured;
      Future<ToolOutput> cancel(Map r, String id, {String? version}) =>
          call('cancel_queued_request', {
            'queue_id': r['queue_id'],
            'expected_version': version ?? r['version'],
            'request_id': id,
            'user_request': 'Cancel that request please, I do not need it.',
          });
      await expectLater(
        cancel(b, 'chat-op-0007', version: 'not-the-version'),
        throwsA(predicate((e) => '$e'.contains('changed since you opened it'))),
      );
      expect(entries().every((e) => e['state'] == 'waiting'), isTrue);
      final done = await cancel(b, 'chat-op-0008');
      expect(done.structured['state'], 'cancelled');
      final repeat = await cancel(b, 'chat-op-0008');
      expect(repeat.text, contains('already recorded'));
      final view = h.automation.requests.view('demo');
      expect(
        [for (final r in view['waiting'] as List) (r as Map)['title']],
        ['Alpha request'],
      );
      expect((view['undoable'] as List).single['title'], 'Bravo request');
      expect(a['queue_id'], isNotNull);
      // Undo stays the Monitor's: the owner can restore what chat cancelled.
      final restored = h.automation.requests.restore(
        'demo',
        '${b['queue_id']}',
        version: '${(view['undoable'] as List).single['version']}',
        requestId: 'undo-op-0001',
        caller: monitorOwner,
      );
      expect(restored['state'], 'waiting');
    },
  );
}
