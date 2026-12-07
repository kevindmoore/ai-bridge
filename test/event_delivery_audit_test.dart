import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/log.dart' as bridge_log;
import 'package:ai_bridge/src/review/completion_events.dart';
import 'package:test/test.dart';

import 'support.dart';

/// The read-only event-delivery audit (EventDeliveryAudit) over records written by the real outbox, completion-event
/// queue and server log. The regression case is one batch: three executions finish together and every event type is
/// published within the same second; one delivery needs a retry, and ChatGPT's single run fetches only one completion.
/// The audit must keep every event id apart, count a retry as another attempt of the same id (a continuation is a
/// separate id), tie an acknowledgment only to the exact id fetched, never tie an owner report to an event id, label
/// event types without an acknowledgment call "receipt unobservable", report ChatGPT display and push as unknown, and
/// write nothing.
void main() {
  final secret = 'whsec_${base64.encode(List<int>.generate(32, (i) => i + 1))}';
  late TestProject tp;
  late ExecutionManager manager;
  late McpEventSubscriptions subs;
  late String state;
  late DateTime now;
  // Scripted HTTP answers per webhook-id; anything unscripted is accepted.
  final answers = <String, List<int>>{};

  Future<WebhookResponse> receiver(Uri url, Map<String, String> headers, List<int> body) async {
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (j['type'] == 'verification') return (status: 200, body: jsonEncode({'challenge': j['challenge']}), error: null);
    final queue = answers[headers['webhook-id']];
    return (status: queue == null || queue.isEmpty ? 200 : queue.removeAt(0), body: '', error: null);
  }

  setUp(() async {
    tp = TestProject.create();
    final config = tp.config(executable: fakeClaudePath, auth: AuthMode.none);
    state = config.stateDir;
    Directory(state).createSync(recursive: true);
    manager = ExecutionManager(config);
    await manager.init();
    now = DateTime.utc(2026, 11, 17, 16, 52, 38);
    answers.clear();
    subs = McpEventSubscriptions(state, projectIds: () => ['demo'], send: receiver, clock: () => now);
    for (final name in allEventNames) {
      await subs.subscribe('owner', {
        'name': name,
        'arguments': {'project_id': 'demo'},
        'delivery': {'mode': 'webhook', 'url': 'https://receiver.example.com/cb/$name', 'secret': secret},
        'cursor': null,
      });
    }
    bridge_log.logSink = File('$state/bridge.log').openWrite(mode: FileMode.append);
  });
  tearDown(() async {
    await bridge_log.logSink?.flush();
    await bridge_log.logSink?.close();
    bridge_log.logSink = null;
    await manager.stopAll();
    manager.dispose();
    tp.dispose();
  });

  McpEventOutbox outbox() => McpEventOutbox(
    state,
    subscriptions: subs,
    lookup: manager.get,
    send: receiver,
    backoff: const [Duration.zero, Duration.zero, Duration.zero],
    clock: () => now,
  );

  Future<Execution> finished() async {
    final e = manager.start('demo', 'Do it. MODE=edit now.', allowRepeat: true);
    await manager.waitFor(e.id, const Duration(seconds: 30));
    return manager.get(e.id)!;
  }

  Map<String, Object?> point(String name, String slug, Execution e, int n) {
    final id = 'evt-sp-$slug-${n.toRadixString(16).padLeft(12, '0')}-o1';
    return {
      'eventId': id,
      'name': name,
      'timestamp': now.toIso8601String(),
      'data': {'event_id': id, 'project_id': 'demo', 'execution_id': e.id, 'kind': slug, 'occurrence': 1},
      'cursor': null,
    };
  }

  /// Waits for the outbox's own retry timers to settle every pending delivery (a test-local bound per check).
  Future<void> settled(List<String> ids, McpEventOutbox o) async {
    for (var i = 0; i < 200; i++) {
      final pending = ids.any((id) => ((o.read(id)?['deliveries'] as Map?)?.values ?? const []).any((v) => (v as Map)['state'] == 'pending'));
      if (!pending) return;
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    fail('deliveries did not settle');
  }

  String fingerprint() {
    final files = Directory(state).listSync(recursive: true).whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    return [for (final f in files) '${f.path} ${f.lengthSync()} ${f.lastModifiedSync().microsecondsSinceEpoch}'].join('\n');
  }

  test('several events handled in one batch: distinct ids, retries of the same id, exact acknowledgments only', () async {
    final a = await finished(), b = await finished(), c = await finished();
    // An earlier event, outside the audited range.
    now = DateTime.utc(2026, 11, 16, 23, 59, 59);
    final o = outbox();
    final early = point(workBlocked, 'blocked_early', c, 99);
    await o.enqueuePoint(early);
    // The batch: everything published at the same instant.
    now = DateTime.utc(2026, 11, 17, 16, 52, 38);
    answers[eventIdFor(a.id)] = [503];
    await o.enqueue(a);
    await o.enqueueContinuation(a);
    await o.enqueue(b);
    await o.enqueueContinuation(b);
    await o.enqueueContinuation(b, revision: 1);
    final points = [
      point(ownerDecisionRequired, 'proposal_approval', a, 1),
      point(workBlocked, 'blocked_prerequisite', a, 2),
      point(workFailed, 'failed_unrecoverable', b, 3),
      point(automationStopped, 'automation_stopped', b, 4),
      point(workEnded, 'ended_goal_completed', c, 5),
      point(ownerDecisionRecorded, 'decision_recorded', a, 6),
      point(workStarted, 'started', c, 7),
    ];
    for (final p in points) {
      await o.enqueuePoint(p);
    }
    final ids = [
      eventIdFor(a.id), continuationEventIdFor(a.id), eventIdFor(b.id), continuationEventIdFor(b.id),
      continuationEventIdFor(b.id, revision: 1), for (final p in points) '${p['eventId']}',
    ];
    await settled(ids, o);
    o.dispose();

    // ChatGPT's single run handles the batch: it fetches A's completion event only and records one owner report for A.
    final queue = CompletionEventQueue(state, lookup: manager.get, payloadOf: (e, id) async => <String, Object?>{});
    await queue.enqueue(a);
    await queue.enqueue(b);
    await queue.acknowledge(eventIdFor(a.id), 'get_completion_event');
    File('$state/executions/${a.id}/completion.json').writeAsStringSync(jsonEncode({
      'owner_report': {'summary': 'Batch report', 'recorded_at': '2026-11-17T16:54:36.326909Z', 'repeats': 0},
    }));
    await bridge_log.logSink!.flush();

    final before = fingerprint();
    final audit = EventDeliveryAudit(state).run(
      'demo',
      from: DateTime.utc(2026, 11, 17),
      to: DateTime.utc(2026, 11, 18),
    );
    expect(fingerprint(), before, reason: 'the audit writes nothing');
    final events = {for (final e in (audit['events'] as List).cast<Map>()) '${e['event_id']}': e};

    // Every distinct id, and only those in range; all eight event types are covered.
    expect(events.keys.toSet(), ids.toSet());
    expect(events, isNot(contains(early['eventId'])));
    expect((audit['events_by_type'] as Map).keys.toSet(), allEventNames.toSet());
    expect((audit['events_by_type'] as Map).values.every((n) => (n as int) >= 1), isTrue, reason: '${audit['events_by_type']}');

    // A retry is another attempt of the SAME id, with each HTTP outcome; the continuation is a separate id.
    final first = (events[eventIdFor(a.id)]!['deliveries'] as List).single as Map;
    expect(first['attempts'], 2);
    expect(first['retries_of_this_id'], 1);
    expect([for (final x in first['attempt_history'] as List) (x as Map)['http_status']], [503, 200]);
    expect(first['attempt_history_completeness'], 'complete');
    expect(first['state'], 'delivered');
    expect(first['last_http_status'], 200);
    final cont = events[continuationEventIdFor(a.id)]!;
    expect(cont['kind'], 'continuation');
    expect(cont['continues_event_id'], eventIdFor(a.id));
    expect(((cont['deliveries'] as List).single as Map)['retries_of_this_id'], 0);
    final rev = events[continuationEventIdFor(b.id, revision: 1)]!;
    expect(rev['continuation_revision'], 1);
    expect(rev['continues_event_id'], eventIdFor(b.id));

    // Acknowledgment: only A's completion id, which was fetched; never its continuation; B none; others unobservable.
    final ackA = events[eventIdFor(a.id)]!['acknowledgment'] as Map;
    expect(ackA['state'], 'acknowledged');
    expect(ackA['fetch_count'], 1);
    expect(ackA['first_acknowledged_at'], isNotNull);
    expect((cont['acknowledgment'] as Map)['state'], 'not attributable to this id');
    expect((events[eventIdFor(b.id)]!['acknowledgment'] as Map)['state'], 'none recorded');
    for (final p in points) {
      expect((events['${p['eventId']}']!['acknowledgment'] as Map)['state'], EventDeliveryAudit.receiptUnobservable);
    }

    // The one owner report is execution context for A's events only, never tied to an event id.
    for (final e in events.values) {
      final r = e['owner_report'] as Map;
      expect(r['tied_to_event_id'], isFalse);
      final at = (r['execution_context'] as Map)['owner_report_recorded_at'];
      expect(at, e['execution_id'] == a.id ? '2026-11-17T16:54:36.326909Z' : isNull);
      expect(e['chatgpt_display'], EventDeliveryAudit.unknown);
      expect(e['chatgpt_push'], EventDeliveryAudit.unknown);
    }

    final text = EventDeliveryAudit.render(audit);
    expect(text, contains('(1 retry of this id)'));
    expect(text, contains('acknowledgment: receipt unobservable'));
    expect(text, contains('ChatGPT display: unknown  push: unknown'));
  });

  test('an attempt the retained log no longer holds is reported as partial history, never filled in', () async {
    final a = await finished();
    answers[eventIdFor(a.id)] = [503, 502];
    final o = outbox();
    await o.enqueue(a);
    await settled([eventIdFor(a.id)], o);
    o.dispose();
    await bridge_log.logSink!.flush();
    // The log rotated away: keep only the last delivery line.
    final log = File('$state/bridge.log');
    final lines = log.readAsLinesSync().where((l) => l.contains('MCP events: ')).toList();
    log.writeAsStringSync('${lines.last}\n');
    final d = (((EventDeliveryAudit(state).run('demo')['events'] as List).single as Map)['deliveries'] as List).single as Map;
    expect(d['attempts'], 3);
    expect(d['retries_of_this_id'], 2);
    expect((d['attempt_history'] as List), hasLength(1));
    expect(d['attempt_history_completeness'], 'partial (1 of 3 attempts in the retained log)');
    expect(d['last_http_status'], 200);
  });
}
