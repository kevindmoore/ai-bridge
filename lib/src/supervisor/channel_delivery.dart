import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../log.dart';
import '../mcp/webhook_transport.dart' show WebhookResponse;
import '../review/completion_events.dart' show eventIdFor;
import '../state_file.dart';
import 'channel_server.dart' show channelSecretHeader;
import 'supervisor_paths.dart';
import 'supervisor_settings.dart';

/// One bounded request (not a workflow limit): the attempt ends, the outbox
/// retries.
const channelRequestTimeout = Duration(seconds: 10);

/// Waits between delivery attempts; the last interval repeats forever (a
/// missing supervisor session is a recoverable condition, never a reason to
/// stop retrying).
const channelBackoff = [
  Duration(seconds: 5),
  Duration(seconds: 15),
  Duration(seconds: 30),
  Duration(minutes: 1),
  Duration(minutes: 5),
];

/// Why [url] may not be a channel address, or null. Only
/// `http://127.0.0.1:<port>/event`: the literal loopback address, an
/// explicit port, no credentials, no other host (no DNS is ever consulted).
String? channelUrlProblem(Uri url) {
  if (url.scheme != 'http') return 'channel delivery uses http on loopback';
  if (url.host != '127.0.0.1') {
    return 'channel delivery is only allowed to 127.0.0.1';
  }
  if (!url.hasPort) return 'channel address needs an explicit port';
  if (url.userInfo.isNotEmpty) return 'channel address must not carry credentials';
  if (url.hasFragment || url.hasQuery) return 'channel address has no query or fragment';
  if (url.path != '/event') return 'channel path must be /event';
  return null;
}

/// Sends one POST to the local channel. Refuses any address that is not the
/// loopback channel address; never follows redirects; uses no proxy.
Future<WebhookResponse> sendLocalChannel(
  Uri url,
  Map<String, String> headers,
  List<int> body,
) async {
  final problem = channelUrlProblem(url);
  if (problem != null) return (status: null, body: '', error: problem);
  final client = HttpClient()
    ..connectionTimeout = channelRequestTimeout
    ..findProxy = ((_) => 'DIRECT');
  try {
    final req = await client.postUrl(url).timeout(channelRequestTimeout);
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.headers.contentType = ContentType.json;
    req.contentLength = body.length;
    req.add(body);
    final res = await req.close().timeout(channelRequestTimeout);
    final text = await res
        .transform(utf8.decoder)
        .join()
        .timeout(channelRequestTimeout);
    return (
      status: res.statusCode,
      body: text.length > 2048 ? text.substring(0, 2048) : text,
      error: null,
    );
  } catch (e) {
    return (status: null, body: '', error: 'network: ${e.runtimeType}');
  } finally {
    client.close(force: true);
  }
}

typedef ChannelSend =
    Future<WebhookResponse> Function(
      Uri url,
      Map<String, String> headers,
      List<int> body,
    );

/// The event body the channel receives.
Map<String, Object?> channelEventBody(Execution e, String? reviewStatus) {
  final finished = (e.finishedAt ?? DateTime.now().toUtc()).toIso8601String();
  return {
    'event_id': eventIdFor(e.id),
    'execution_id': e.id,
    'project': e.projectId,
    'state': e.lifecycle,
    'finished_at': finished,
    'review_status': reviewStatus ?? 'not_reviewed',
    'summary_line':
        'Execution ${e.id} of ${e.projectId} finished: ${e.lifecycle}; review status ${reviewStatus ?? 'not_reviewed'}. '
        'Fetch details with get_execution_summary and review it independently.',
  };
}

/// Durable delivery of completion events to the Claude channel of projects
/// whose supervisor is `claude`: one record per event under
/// `<state>/supervisor_deliveries/`, resumed after a restart, retried with
/// backoff while the channel is down. It never blocks or fails a run.
class SupervisorChannelOutbox {
  SupervisorChannelOutbox(
    this.stateDir, {
    required this.readConfig,
    required this.reviewStatusOf,
    this.mirror,
    ChannelSend? send,
    this.backoff = channelBackoff,
  }) : send = send ?? sendLocalChannel;

  final String stateDir;

  /// The raw config, re-read on each use so a switch applies live.
  final Map<String, dynamic>? Function() readConfig;

  /// The completion record's review status for [e].
  final String? Function(Execution e) reviewStatusOf;

  /// Records the delivery state on the completion event
  /// (`CompletionEventQueue.recordSupervisorDelivery`).
  final void Function(String eventId, Map<String, Object?> state)? mirror;
  final ChannelSend send;
  final List<Duration> backoff;
  final Map<String, Timer> _timers = {};
  final Set<String> _inflight = {};
  bool _disposed = false;

  String get _dir => '$stateDir/supervisor_deliveries';
  String _path(String id) => '$_dir/$id.json';

  Map<String, Object?>? read(String id) {
    final r = readStateJson(_path(id));
    return r.missing || r.fault != null ? null : r.map;
  }

  bool _claude(String project) {
    final raw = readConfig();
    return raw != null && claudeSupervised(raw, project);
  }

  /// Queues and sends the completion event of [e] when its project is
  /// supervised by Claude. Never throws.
  Future<void> enqueue(Execution e) async {
    try {
      if (_disposed || isActive(e.state) || !_claude(e.projectId)) return;
      final id = eventIdFor(e.id);
      if (read(id) != null) return;
      Directory(_dir).createSync(recursive: true);
      writeAtomic(
        _path(id),
        jsonEncode({
          'event_id': id,
          'execution_id': e.id,
          'project': e.projectId,
          'state': 'pending',
          'attempts': 0,
          'body': channelEventBody(e, reviewStatusOf(e)),
          'queued_at': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await _deliver(id);
    } catch (err) {
      log('Supervisor channel: could not queue ${e.id}: $err');
    }
  }

  /// Queues and sends one owner-facing event that is not a completion (2026-11-25: "request held", so the supervisor
  /// reports a held queued request at once). One record per [id]: a repeat adds nothing and never resends. Only a project
  /// supervised by Claude receives it. Never throws.
  Future<void> enqueueEvent(String id, String project, Map<String, Object?> body) async {
    try {
      if (_disposed || !_claude(project)) return;
      if (read(id) != null) return;
      Directory(_dir).createSync(recursive: true);
      writeAtomic(
        _path(id),
        jsonEncode({
          'event_id': id,
          'project': project,
          'kind': 'event',
          'state': 'pending',
          'attempts': 0,
          'body': body,
          'queued_at': DateTime.now().toUtc().toIso8601String(),
        }),
      );
      await _deliver(id);
    } catch (err) {
      log('Supervisor channel: could not queue event $id: $err');
    }
  }

  /// Startup: pending deliveries from before a restart are sent again.
  Future<void> start() async {
    final d = Directory(_dir);
    if (!d.existsSync()) return;
    for (final f in d.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      final id = f.uri.pathSegments.last.replaceFirst('.json', '');
      if (read(id)?['state'] == 'pending') await _deliver(id);
    }
  }

  Future<void> _deliver(String id) async {
    final rec = read(id);
    if (_disposed || rec == null || rec['state'] != 'pending') return;
    if (!_inflight.add(id)) return;
    try {
      final project = '${rec['project']}';
      final raw = readConfig();
      if (raw == null || !claudeSupervised(raw, project)) {
        // Switched back to ChatGPT while pending: the ChatGPT path owns it.
        _save(id, {...rec, 'state': 'superseded', 'reason': 'The supervisor was switched away from claude; not sent.'});
        return;
      }
      final dir = supervisorDir(stateDir, project);
      final secret = readChannelSecret(dir);
      final attempts = ((rec['attempts'] as int?) ?? 0) + 1;
      WebhookResponse res;
      if (secret == null) {
        res = (status: null, body: '', error: 'no channel secret yet (run ./bridge supervise $project)');
      } else {
        res = await send(
          Uri.parse('http://127.0.0.1:${channelPort(raw, project)}/event'),
          {channelSecretHeader: secret},
          utf8.encode(jsonEncode(rec['body'])),
        );
      }
      final ok = res.status != null && res.status! >= 200 && res.status! < 300;
      final now = DateTime.now().toUtc();
      if (ok) {
        _save(id, {
          ...rec,
          'state': 'delivered',
          'attempts': attempts,
          'delivered_at': now.toIso8601String(),
          'last_error': null,
          'next_attempt_at': null,
        });
        log('Supervisor channel: $id delivered.');
      } else {
        final wait = backoff[(attempts - 1).clamp(0, backoff.length - 1)];
        _save(id, {
          ...rec,
          'state': 'pending',
          'attempts': attempts,
          'last_error': res.error ?? 'HTTP ${res.status}',
          'next_attempt_at': now.add(wait).toIso8601String(),
        });
        log('Supervisor channel: $id not delivered (attempt $attempts): ${res.error ?? 'HTTP ${res.status}'}; will retry.');
        _schedule(id, wait);
      }
    } catch (err) {
      log('Supervisor channel: delivery of $id failed: $err');
    } finally {
      _inflight.remove(id);
    }
  }

  void _schedule(String id, Duration wait) {
    if (_disposed) return;
    _timers[id]?.cancel();
    _timers[id] = Timer(wait, () {
      _timers.remove(id);
      unawaited(_deliver(id));
    });
  }

  void _save(String id, Map<String, Object?> rec) {
    writeAtomic(_path(id), jsonEncode(rec));
    // Only a completion event has a completion record to mirror the delivery state onto.
    if (rec['kind'] == 'event') return;
    try {
      mirror?.call(id, {
        'state': rec['state'],
        'attempts': rec['attempts'],
        'delivered_at': rec['delivered_at'],
        'last_error': rec['last_error'],
        'next_attempt_at': rec['next_attempt_at'],
      });
    } catch (_) {}
  }

  void dispose() {
    _disposed = true;
    for (final t in _timers.values) {
      t.cancel();
    }
  }
}
