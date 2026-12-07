import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import '../state_file.dart';
import '../execution/execution.dart';
import '../log.dart';
import '../review/completion_events.dart'
    show continuationEventIdFor, eventIdFor;
import '../state_lock.dart';
import 'mcp_events.dart';
import 'webhook_transport.dart';

/// Waits between delivery attempts of one event to one subscription. The
/// list is bounded, as MCP Events requires; after the last attempt the
/// delivery is `failed` (shown on the dashboard) and the completion stays
/// reviewable through get_pending_handoff and the Mac's handoff.
const mcpEventBackoff = [
  Duration(seconds: 30),
  Duration(minutes: 1),
  Duration(minutes: 2),
  Duration(minutes: 5),
  Duration(minutes: 15),
  Duration(minutes: 30),
  Duration(hours: 1),
  Duration(hours: 2),
];

/// `execution.completed` deliveries, one durable record per event in
/// `state/mcp_events/deliveries/<event id>.json` with a state per
/// subscription. Enqueued once the execution's evidence is final; resumed
/// after a restart. A 2xx proves only that the callback received it.
class McpEventOutbox {
  McpEventOutbox(
    this.stateDir, {
    required this.subscriptions,
    required this.lookup,
    WebhookSend? send,
    this.backoff = mcpEventBackoff,
    DateTime Function()? clock,
    this.suppressed,
  }) : send = send ?? sendWebhook,
       _clock = clock ?? (() => DateTime.now().toUtc());

  final String stateDir;
  final McpEventSubscriptions subscriptions;
  final Execution? Function(String id) lookup;
  final WebhookSend send;
  final List<Duration> backoff;

  /// True for a project whose supervisor is Claude: ChatGPT event delivery
  /// for it is off (nothing is queued or sent to a ChatGPT subscription).
  final bool Function(String projectId)? suppressed;
  final DateTime Function() _clock;
  final Map<String, Timer> _timers = {};
  final Set<String> _inflight = {};
  final StreamController<String> _changes = StreamController.broadcast();
  bool _disposed = false;

  /// Event ids whose delivery state changed (for the dashboard).
  Stream<String> get changes => _changes.stream;

  String get _dir => '$stateDir/mcp_events/deliveries';
  String _path(String eventId) => '$_dir/$eventId.json';

  Map<String, Object?>? read(String eventId) {
    if (!RegExp(r'^(?:evt-exec_\d{8}_\d{6}_[0-9a-f]{6}(?:-continuation(?:-r\d+)?)?|evt-sp-[a-z_]+-[0-9a-f]{12}-o\d+)$').hasMatch(eventId)) return null;
    final r = readStateJson(_path(eventId));
    if (r.missing) return null;
    // Damaged delivery state is not "never queued": re-queueing would resend what may already have been delivered.
    return r.fault != null ? faultMarker(r.fault!) : r.map;
  }

  void _write(Map<String, Object?> r) {
    Directory(_dir).createSync(recursive: true);
    final id = r['event_id'] as String;
    guardWrite(_path(id));
    writeAtomic(_path(id), jsonEncode(r));
    if (!_changes.isClosed) _changes.add(id);
  }

  /// The event body (identical bytes for every subscription and attempt
  /// apart from nothing: the signature carries the attempt's timestamp).
  /// A continuation event ([continuationEventIdFor]) is the same event
  /// under its own id; its evidence still names the completion event.
  static Map<String, Object?> eventBody(Execution e, {String? eventId}) {
    final id = eventId ?? eventIdFor(e.id);
    final at = (e.finishedAt ?? DateTime.now().toUtc()).toIso8601String();
    return {
      'eventId': id,
      'name': executionCompleted,
      'timestamp': at,
      'data': {
        'event_id': id,
        'project_id': e.projectId,
        'execution_id': e.id,
        'completed_at': at,
        'final_state': e.lifecycle,
        'evidence': {
          'tool': 'get_completion_event',
          'event_id': eventIdFor(e.id),
        },
      },
      'cursor': null,
    };
  }

  /// Records the completion of [e] for every matching active subscription
  /// (once per event: a repeat adds only subscriptions not yet included)
  /// and sends it.
  Future<void> enqueue(Execution e) => _enqueue(e, eventIdFor(e.id));

  /// After a review of [e] is recorded, wakes the subscription's task once
  /// more to continue (launch the authorized successor, or report why it
  /// cannot): the review and the continuation are separate operations, so
  /// a reviewer that ends before launching never strands the next cycle.
  /// One such event per execution; a repeat adds nothing. The successor
  /// itself stays one per predecessor (the launch refuses a second).
  /// [revision] > 0: the continuation after a reclassification of the
  /// execution's evidence changed what may follow it (its own event id).
  Future<void> enqueueContinuation(Execution e, {int revision = 0}) => _enqueue(
    e,
    continuationEventIdFor(e.id, revision: revision),
    kind: 'continuation',
  );

  /// Records a stopping-point event (`StoppingPoints`) for every active subscription to its event name and sends it.
  /// The body is stored with the record and never rebuilt: what was committed is what is delivered, on every retry
  /// and after a restart. A repeat with the same id adds only subscriptions that were not yet included (a
  /// subscription created later still receives the event that is current for it); it never resets a delivered or
  /// failed delivery, so a repeated or restarted detection cannot send the same stopping point twice.
  Future<void> enqueuePoint(Map<String, Object?> body) async {
    final id = '${body['eventId']}';
    final name = '${body['name']}';
    final project = '${(body['data'] as Map)['project_id']}';
    if (suppressed?.call(project) == true) return;
    final existing = read(id);
    if (faultOf(existing) != null) {
      log('MCP events: delivery record for $id is unreadable (${faultOf(existing)!['kind']}); nothing was queued or sent.');
      return;
    }
    final subs = subscriptions.activeFor(project, name: name);
    Directory(_dir).createSync(recursive: true);
    StateLock.run('$_dir/$id.lock', () {
      final r = read(id) ??
          {
            'event_id': id,
            'execution_id': (body['data'] as Map)['execution_id'],
            'project_id': project,
            'kind': 'stopping_point',
            'name': name,
            'body': body,
            'queued_at': _clock().toIso8601String(),
            'deliveries': <String, Object?>{},
          };
      final d = (r['deliveries'] as Map).cast<String, Object?>();
      for (final s in subs) {
        final prior = d['${s['id']}'];
        if (prior == null || (prior as Map)['state'] == 'not_sent') {
          d['${s['id']}'] = prior == null ? (_handledByPredecessor(r, '${s['id']}', project, name) ?? {'state': 'pending', 'attempts': 0}) : {'state': 'pending', 'attempts': 0};
        }
      }
      _write({...r, 'deliveries': d});
    });
    await _deliverAll(id);
  }


  /// Whether [r] was already delivered (HTTP 2xx) to an EARLIER registration of this destination that has since ended
  /// (unsubscribed, expired, gone or removed), while no other live subscription holds the event: a re-registration after a
  /// task was disabled and enabled again is the same reviewer, and handing it the old event is a replay. A second live
  /// destination (another chat) that subscribes later is a different reviewer and still receives the event that is current
  /// for it. Nothing is reset or deleted; the new subscription records why it was not sent.
  Map<String, Object?>? _handledByPredecessor(Map<String, Object?> r, String subId, String project, String name) {
    final d = (r['deliveries'] as Map).cast<String, Object?>();
    final live = {for (final s in subscriptions.activeFor(project, name: name)) '${s['id']}'};
    final endedDelivered = [
      for (final e in d.entries)
        if (e.key != subId && !live.contains(e.key) && (e.value as Map)['state'] == 'delivered') e.key,
    ];
    if (endedDelivered.isEmpty) return null;
    if (live.any((id) => id != subId)) return null;
    return {
      'state': 'handled_by_predecessor',
      'attempts': 0,
      'reason': 'Already delivered (HTTP 2xx) to an earlier registration of this destination that has ended; not sent again.',
      'predecessors': endedDelivered,
      'decided_at': _clock().toIso8601String(),
    };
  }

  Future<void> _enqueue(Execution e, String id, {String? kind}) async {
    if (isActive(e.state)) return;
    if (suppressed?.call(e.projectId) == true) return;
    final subs = subscriptions.activeFor(e.projectId);
    Directory(_dir).createSync(recursive: true);
    final existing = read(id);
    if (faultOf(existing) != null) {
      // Never rebuild a damaged delivery record from "absent": that could resend a delivered event. It stays for the
      // owner's reconciliation; the damaged file is preserved.
      log('MCP events: delivery record for $id is unreadable (${faultOf(existing)!['kind']}); nothing was queued or sent.');
      return;
    }
    StateLock.run('$_dir/$id.lock', () {
      final r =
          read(id) ??
          {
            'event_id': id,
            'execution_id': e.id,
            'project_id': e.projectId,
            'kind': ?kind,
            'queued_at': _clock().toIso8601String(),
            'deliveries': <String, Object?>{},
          };
      final d = (r['deliveries'] as Map).cast<String, Object?>();
      for (final s in subs) {
        // A `not_sent` entry never reached the endpoint (the subscription
        // had ended); with the subscription active again it is due. A
        // `failed` or `delivered` entry is never reset: that could resend.
        final prior = d['${s['id']}'];
        if (prior == null || (prior as Map)['state'] == 'not_sent') {
          d['${s['id']}'] = prior == null ? (_handledByPredecessor(r, '${s['id']}', e.projectId, executionCompleted) ?? {'state': 'pending', 'attempts': 0}) : {'state': 'pending', 'attempts': 0};
        }
      }
      _write({...r, 'deliveries': d});
    });
    await _deliverAll(id);
  }

  /// An explicit local-owner retry starts one new bounded delivery round.
  /// Stable event/subscription identity and lifetime attempts are preserved.
  /// The caller must check that this is still the current actionable event.
  void retry(String eventId, String subId) {
    final current = read(eventId);
    if (current == null) throw StateError('Unknown event.');
    if (faultOf(current) != null) throw StateError('The delivery record is ${faultOf(current)!['kind']}; restore it before retrying.');
    StateLock.run('$_dir/$eventId.lock', () {
      final r = read(eventId)!;
      if (r['body'] is! Map) {
        final e = lookup('${r['execution_id']}');
        if (e == null || isActive(e.state) || e.state == ExecutionState.cancelled) {
          throw StateError('The execution is missing, active or owner-cancelled.');
        }
      }
      final d = (r['deliveries'] as Map).cast<String, Object?>();
      final v = d[subId] as Map?;
      final status = v?['last_status'] as int?;
      if (v?['state'] != 'failed' ||
          !(status == null || status == 408 || status == 425 || status == 429 || status >= 500)) {
        throw StateError('Only an exhausted recoverable transport failure can be retried.');
      }
      final sub = subscriptions.byId(subId);
      final expires = DateTime.tryParse('${sub?['expires_at']}');
      if (sub == null || sub['state'] != 'active' ||
          (expires != null && !expires.isAfter(_clock()))) {
        throw StateError('Subscription inactive or expired; renew the same subscription first.');
      }
      d[subId] = {...v!, 'state': 'pending', 'round_attempts': 0,
        'retry_round': ((v['retry_round'] as int?) ?? 0) + 1,
        'owner_retry_at': _clock().toIso8601String(),
        'next_attempt_at': _clock().toIso8601String()};
      _write({...r, 'deliveries': d});
    });
    _schedule(eventId, read(eventId)!);
  }

  /// Resumes pending deliveries after a restart (each at its due time).
  void start() {
    final d = Directory(_dir);
    if (!d.existsSync()) return;
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      final r = read(f.uri.pathSegments.last.replaceAll('.json', ''));
      if (r == null || faultOf(r) != null) continue;
      final pending = (r['deliveries'] as Map).values.any(
        (v) => (v as Map)['state'] == 'pending',
      );
      if (pending) _schedule('${r['event_id']}', r);
    }
  }

  void _schedule(String eventId, Map<String, Object?> r) {
    if (_disposed) return;
    final due = [
      for (final v in (r['deliveries'] as Map).values)
        if ((v as Map)['state'] == 'pending')
          DateTime.tryParse('${v['next_attempt_at']}') ?? _clock(),
    ];
    if (due.isEmpty) return;
    final at = due.reduce((a, b) => a.isBefore(b) ? a : b);
    final wait = at.difference(_clock());
    _timers[eventId]?.cancel();
    _timers[eventId] = Timer(
      wait.isNegative ? Duration.zero : wait,
      () => unawaited(_deliverAll(eventId)),
    );
  }

  Future<void> _deliverAll(String eventId) async {
    // One pass per event at a time (an enqueue and a retry timer must not
    // send the same delivery twice); a pass reschedules what remains.
    if (!_inflight.add(eventId)) return;
    try {
      final r = read(eventId);
      if (r == null || faultOf(r) != null) return;
      final List<int> body;
      if (r['body'] is Map) {
        body = utf8.encode(jsonEncode(r['body']));
      } else {
        final e = lookup('${r['execution_id']}');
        if (e == null) return;
        body = utf8.encode(jsonEncode(eventBody(e, eventId: eventId)));
      }
      if (body.length > maxWebhookBody) {
        log('MCP events: $eventId exceeds 256 KiB; not sent.');
        return;
      }
      final now = _clock();
      for (final entry in (r['deliveries'] as Map).entries) {
        final v = (entry.value as Map).cast<String, Object?>();
        if (v['state'] != 'pending') continue;
        final due = DateTime.tryParse('${v['next_attempt_at']}');
        if (due != null && due.isAfter(now)) continue;
        await _attempt(eventId, '${entry.key}', body);
      }
    } finally {
      _inflight.remove(eventId);
    }
    final after = read(eventId);
    if (after != null && faultOf(after) == null) _schedule(eventId, after);
  }

  Future<void> _attempt(String eventId, String subId, List<int> body) async {
    final sub = subscriptions.byId(subId);
    final now = _clock();
    if (sub != null &&
        sub['state'] == 'active' &&
        (subscriptions.isPaused?.call(subId) ?? false)) {
      return _update(eventId, subId, {
        'state': 'not_sent',
        'reason': 'subscription paused by the owner',
      });
    }
    if (sub == null ||
        sub['state'] != 'active' ||
        (sub['expires_at'] != null &&
            !DateTime.parse('${sub['expires_at']}').isAfter(now))) {
      return _update(eventId, subId, {
        'state': 'not_sent',
        'reason': sub == null
            ? 'subscription removed'
            : sub['state'] != 'active'
            ? 'subscription ${sub['state']}'
            : 'subscription expired',
      });
    }
    final ts = now.millisecondsSinceEpoch ~/ 1000;
    final r = await send(Uri.parse('${sub['url']}'), {
      'Content-Type': 'application/json',
      'webhook-id': eventId,
      'webhook-timestamp': '$ts',
      'webhook-signature': webhookSignature(
        subscriptions.keysOf(sub),
        eventId,
        ts,
        body,
      ),
      'X-MCP-Subscription-Id': subId,
    }, body);
    final attempts =
        (((read(eventId)?['deliveries'] as Map?)?[subId] as Map?)?['attempts']
                as int? ??
            0) +
        1;
    final previous = ((read(eventId)?['deliveries'] as Map?)?[subId] as Map?) ?? const {};
    final roundAttempts = ((previous['round_attempts'] ?? previous['attempts']) as int? ?? 0) + 1;
    final status = r.status;
    final common = {
      'attempts': attempts,
      'round_attempts': roundAttempts,
      'last_attempt_at': now.toIso8601String(),
      'last_status': status,
      'last_error': r.error,
    };
    if (r.error == null && status != null && status >= 200 && status < 300) {
      log('MCP events: $eventId delivered to $subId (HTTP $status).');
      return _update(eventId, subId, {
        ...common,
        'state': 'delivered',
        'delivered_at': now.toIso8601String(),
      });
    }
    if (status == 410) subscriptions.markGone(subId);
    final permanent = status == 410 || status == 413;
    final last = roundAttempts >= backoff.length;
    log(
      'MCP events: $eventId to $subId not delivered '
      '(${status == null ? r.error : 'HTTP $status'}); '
      '${permanent || last ? 'not retried' : 'retrying'}.',
    );
    _update(eventId, subId, {
      ...common,
      'state': permanent || last ? 'failed' : 'pending',
      if (!permanent && !last)
        'next_attempt_at': now
            .add(backoff[min(roundAttempts, backoff.length) - 1])
            .toIso8601String(),
    });
  }

  void _update(String eventId, String subId, Map<String, Object?> v) =>
      StateLock.run('$_dir/$eventId.lock', () {
        final r = read(eventId);
        if (r == null || faultOf(r) != null) return;
        final d = (r['deliveries'] as Map).cast<String, Object?>();
        d[subId] = {...((d[subId] as Map?) ?? const {}), ...v};
        _write({...r, 'deliveries': d});
      });

  void dispose() {
    _disposed = true;
    for (final t in _timers.values) {
      t.cancel();
    }
    _changes.close();
  }
}
