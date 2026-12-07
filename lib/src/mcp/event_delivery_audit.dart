import 'dart:convert';
import 'dart:io';

import '../state_file.dart';
import 'mcp_events.dart';

/// A read-only audit of MCP event delivery for one project and time range, across every event type the Bridge
/// publishes ([allEventNames]). It reads durable records only and writes nothing: no lock, no directory, no retry.
///
/// What each source can and cannot establish:
/// - `mcp_events/deliveries/<event id>.json`: the event's publication (queued_at), and per subscription its state, its
///   lifetime attempt count, owner retry rounds and the LAST attempt's time and HTTP outcome. Earlier attempts are not
///   kept there.
/// - The server log (`bridge.log*`, `logs/server.log*`): one line per webhook attempt with its outcome, while the log is
///   retained. When fewer attempts are logged than recorded, the history is reported as partial, never filled in.
/// - `completion_events/<evt-exec_…>.json`: the one acknowledgment mechanism. `get_completion_event` names the
///   completion event id, so a fetch is tied to that exact id only. A continuation event (`…-continuation[-rN]`) points
///   its evidence at the completion id, so a fetch never identifies the continuation. Stopping-point and transition
///   events have no acknowledgment mechanism: "receipt unobservable".
/// - `executions/<id>/completion.json`: the owner report is recorded per execution (`record_owner_report` takes an
///   execution id, not an event id), so it is never attributed to one event. A report failure carries the execution's
///   completion event id stamped by the Bridge, which does not identify the event the run handled either.
/// - Nothing the Bridge holds is a receipt from ChatGPT's display or push layer: both are always "unknown".
class EventDeliveryAudit {
  EventDeliveryAudit(this.stateDir, {List<String>? logFiles}) : logFiles = logFiles ?? defaultLogFiles(stateDir);

  final String stateDir;
  final List<String> logFiles;

  static const receiptUnobservable = 'receipt unobservable';
  static const unknown = 'unknown';

  /// The server's own log sink and its rotations, then the captured stderr log and its rotations. Both carry the same
  /// lines; duplicates are removed when they are read.
  static List<String> defaultLogFiles(String stateDir) => [
    for (final base in ['$stateDir/bridge.log', '$stateDir/logs/server.log'])
      for (final suffix in ['.2', '.1', '']) '$base$suffix',
  ];

  static final _delivered = RegExp(r'^(\S+) MCP events: (\S+) delivered to (\S+) \((.+)\)\.$');
  static final _notDelivered = RegExp(r'^(\S+) MCP events: (\S+) to (\S+) not delivered \((.+)\); (retrying|not retried)\.$');

  /// Every logged webhook attempt, by event id then subscription id, oldest first. Log timestamps are the server's
  /// local time; they are converted to UTC on this machine, which wrote them.
  Map<String, Map<String, List<Map<String, Object?>>>> _loggedAttempts(Set<String> ids) {
    final out = <String, Map<String, List<Map<String, Object?>>>>{};
    final seen = <String>{};
    for (final path in logFiles) {
      final f = File(path);
      if (!f.existsSync()) continue;
      // A rotation can cut a line mid-character: decode leniently.
      final lines = const LineSplitter().convert(utf8.decode(f.readAsBytesSync(), allowMalformed: true));
      for (final line in lines) {
        if (!line.contains(' MCP events: ')) continue;
        final d = _delivered.firstMatch(line), n = d == null ? _notDelivered.firstMatch(line) : null;
        final m = d ?? n;
        if (m == null || !ids.contains(m.group(2)) || !seen.add(line)) continue;
        final local = DateTime.tryParse(m.group(1)!);
        if (local == null) continue;
        final outcome = m.group(4)!;
        out.putIfAbsent(m.group(2)!, () => {}).putIfAbsent(m.group(3)!, () => []).add({
          // Written when the attempt's response (or transport error) came back, so slightly after the send time.
          'logged_at': local.toUtc().toIso8601String(),
          'outcome': outcome,
          'http_status': int.tryParse(RegExp(r'^HTTP (\d{3})$').firstMatch(outcome)?.group(1) ?? ''),
          'delivered': d != null,
          if (n != null) 'then': n.group(5),
        });
      }
    }
    for (final bySub in out.values) {
      for (final list in bySub.values) {
        list.sort((a, b) => '${a['logged_at']}'.compareTo('${b['logged_at']}'));
      }
    }
    return out;
  }

  /// The audit of [project]'s events published in [from, to) (either bound open when null).
  Map<String, Object?> run(String project, {DateTime? from, DateTime? to}) {
    final dir = Directory('$stateDir/mcp_events/deliveries');
    final records = <Map<String, Object?>>[];
    final unreadable = <String>[];
    if (dir.existsSync()) {
      for (final f in dir.listSync().whereType<File>()) {
        if (!f.path.endsWith('.json')) continue;
        final r = readStateJson(f.path);
        if (r.fault != null) {
          unreadable.add(f.uri.pathSegments.last);
          continue;
        }
        final m = r.map;
        if (m == null || m['project_id'] != project) continue;
        final at = DateTime.tryParse('${m['queued_at']}');
        if (at == null || (from != null && at.isBefore(from)) || (to != null && !at.isBefore(to))) continue;
        records.add(m);
      }
    }
    records.sort((a, b) => '${a['queued_at']}${a['event_id']}'.compareTo('${b['queued_at']}${b['event_id']}'));
    final logged = _loggedAttempts({for (final r in records) '${r['event_id']}'});
    final events = [for (final r in records) _event(r, logged['${r['event_id']}'] ?? const {})];
    final byType = {
      for (final name in allEventNames) name: events.where((e) => e['event_type'] == name).length,
    };
    return {
      'project': project,
      'from': from?.toUtc().toIso8601String(),
      'to': to?.toUtc().toIso8601String(),
      'read_only': true,
      'event_count': events.length,
      'events_by_type': byType,
      'events': events,
      'unreadable_delivery_records': unreadable..sort(),
      'log_files_read': [for (final p in logFiles) if (File(p).existsSync()) p],
      'notes': [
        'Publication time is when the Bridge committed the event to its delivery outbox (queued_at).',
        'Webhook attempts: the delivery record keeps every attempt\'s count but only the last attempt\'s time and outcome; the per-attempt list comes from the retained server log (each line is written when the response returns, so logged_at trails the send) and is marked partial when the log no longer holds every attempt.',
        'A retry is another attempt of the SAME event id to the same subscription; a continuation event is a separate event id.',
        'Acknowledgment exists only for execution.completed, through get_completion_event naming that exact completion event id. Stopping-point and transition events: $receiptUnobservable.',
        'Owner reports are recorded per execution, never per event id; they are shown only as execution context.',
        'ChatGPT display and push: $unknown. The Bridge receives no receipt from that layer.',
      ],
    };
  }

  Map<String, Object?> _event(Map<String, Object?> r, Map<String, List<Map<String, Object?>>> logged) {
    final id = '${r['event_id']}';
    final name = '${r['name'] ?? executionCompleted}';
    final executionId = r['execution_id'] as String?;
    final continuation = RegExp(r'^(evt-exec_\d{8}_\d{6}_[0-9a-f]{6})-continuation(?:-r(\d+))?$').firstMatch(id);
    final kind = continuation != null
        ? 'continuation'
        : name == executionCompleted
        ? 'completion'
        : transitionEvents.contains(name)
        ? 'transition'
        : 'stopping_point';
    final deliveries = <Map<String, Object?>>[];
    for (final entry in ((r['deliveries'] as Map?) ?? const {}).entries) {
      final v = (entry.value as Map).cast<String, Object?>();
      final attempts = (v['attempts'] as int?) ?? 0;
      final history = logged['${entry.key}'] ?? const <Map<String, Object?>>[];
      deliveries.add({
        'subscription_id': entry.key,
        'state': v['state'],
        'attempts': attempts,
        'retries_of_this_id': attempts > 1 ? attempts - 1 : 0,
        'owner_retry_rounds': v['retry_round'] ?? 0,
        'owner_retry_at': ?v['owner_retry_at'],
        'last_attempt_at': v['last_attempt_at'],
        'last_http_status': v['last_status'],
        'last_error': v['last_error'],
        'delivered_at': v['delivered_at'],
        'next_attempt_at': ?v['next_attempt_at'],
        'not_sent_reason': ?v['reason'],
        'handled_by_predecessor': ?v['predecessors'],
        'attempt_history': history,
        'attempt_history_completeness': attempts == 0
            ? 'no attempts'
            : history.length >= attempts
            ? 'complete'
            : history.isEmpty
            ? 'not retained (only the count and the last outcome are recorded)'
            : 'partial (${history.length} of $attempts attempts in the retained log)',
      });
    }
    deliveries.sort((a, b) => '${a['subscription_id']}'.compareTo('${b['subscription_id']}'));
    return {
      'event_id': id,
      'event_type': name,
      'kind': kind,
      if (continuation != null) ...{
        'continues_event_id': continuation.group(1),
        'continuation_revision': int.tryParse(continuation.group(2) ?? '') ?? 0,
      },
      'execution_id': executionId,
      'published_at': r['queued_at'],
      'event_timestamp': (r['body'] as Map?)?['timestamp'],
      'deliveries': deliveries,
      'acknowledgment': _acknowledgment(id, kind, '${r['queued_at']}'),
      'owner_report': _ownerReport(executionId, '${r['queued_at']}'),
      'chatgpt_display': unknown,
      'chatgpt_push': unknown,
    };
  }

  Map<String, Object?> _acknowledgment(String id, String kind, String publishedAt) {
    switch (kind) {
      case 'stopping_point' || 'transition':
        return {'state': receiptUnobservable, 'mechanism': 'none: the event type has no acknowledgment call'};
      case 'continuation':
        return {
          'state': 'not attributable to this id',
          'mechanism': 'get_completion_event names the completion event id; a fetch never identifies the continuation event',
        };
    }
    final r = readStateJson('$stateDir/completion_events/$id.json');
    if (r.fault != null) return {'state': 'unreadable', 'detail': r.fault!.kind};
    final ev = r.map;
    final at = ev?['acknowledged_at'] as String?;
    if (at == null) return {'state': 'none recorded', 'mechanism': 'get_completion_event'};
    final later = at.compareTo(publishedAt) >= 0;
    return {
      'state': later ? 'acknowledged' : 'fetched before this publication',
      'mechanism': 'get_completion_event',
      'first_acknowledged_at': at,
      'last_fetch_at': ev?['last_fetch_at'],
      'fetch_count': ev?['fetch_count'],
      'acknowledged_by': ev?['acknowledged_by'],
    };
  }

  Map<String, Object?> _ownerReport(String? executionId, String publishedAt) {
    if (executionId == null) return {'tied_to_event_id': false, 'reason': 'no execution recorded for this event'};
    final r = readStateJson('$stateDir/executions/$executionId/completion.json');
    final c = r.map ?? const <String, Object?>{};
    final report = c['owner_report'] as Map?;
    return {
      'tied_to_event_id': false,
      'reason': 'record_owner_report is recorded per execution (execution_id), not per event id',
      'execution_context': {
        'execution_id': executionId,
        'owner_report_recorded_at': report?['recorded_at'],
        if (report?['recorded_at'] is String)
          'owner_report_relative_to_publication': '${report!['recorded_at']}'.compareTo(publishedAt) >= 0 ? 'after' : 'before',
        'owner_report_repeats': report?['repeats'],
        // The Bridge stamps every report failure with the execution's completion event id; the reporter names none.
        'owner_report_failures_at': [
          for (final f in (c['owner_report_failures'] as List?) ?? const [])
            if (f is Map) f['at'],
        ],
        'note': 'Context only: not evidence that this event id was reported.',
      },
    };
  }

  /// A plain-text rendering of [audit] for the CLI.
  static String render(Map<String, Object?> audit) {
    final b = StringBuffer()
      ..writeln('Event delivery audit — ${audit['project']} — ${audit['from'] ?? '(open)'} to ${audit['to'] ?? '(open)'} (read-only)')
      ..writeln('Events: ${audit['event_count']}  ${(audit['events_by_type'] as Map).entries.map((e) => '${e.key}=${e.value}').join('  ')}');
    for (final e in (audit['events'] as List).cast<Map>()) {
      b
        ..writeln()
        ..writeln('${e['event_id']}  [${e['event_type']}, ${e['kind']}${e['continues_event_id'] == null ? '' : ' of ${e['continues_event_id']}'}]')
        ..writeln('  published ${e['published_at']}  execution ${e['execution_id'] ?? '-'}');
      final deliveries = (e['deliveries'] as List).cast<Map>();
      if (deliveries.isEmpty) b.writeln('  webhook: no subscription held this event (nothing sent)');
      for (final d in deliveries) {
        b.writeln('  webhook ${d['subscription_id']}: ${d['state']}, ${d['attempts']} attempt(s)'
            '${d['retries_of_this_id'] == 0 ? '' : ' (${d['retries_of_this_id']} retr${d['retries_of_this_id'] == 1 ? 'y' : 'ies'} of this id)'}'
            ', last ${d['last_http_status'] == null ? (d['last_error'] ?? '-') : 'HTTP ${d['last_http_status']}'} at ${d['last_attempt_at'] ?? '-'}'
            '${d['delivered_at'] == null ? '' : ', delivered ${d['delivered_at']}'}'
            '${d['not_sent_reason'] == null ? '' : ', not sent: ${d['not_sent_reason']}'}');
        for (final a in (d['attempt_history'] as List).cast<Map>()) {
          b.writeln('    attempt (logged ${a['logged_at']}): ${a['outcome']}${a['then'] == null ? '' : ' (${a['then']})'}');
        }
        b.writeln('    history: ${d['attempt_history_completeness']}');
      }
      final ack = e['acknowledgment'] as Map;
      b.writeln('  acknowledgment: ${ack['state']}${ack['first_acknowledged_at'] == null ? '' : ' ${ack['first_acknowledged_at']} (fetches ${ack['fetch_count']}, last ${ack['last_fetch_at']})'}');
      final report = e['owner_report'] as Map;
      final ctx = report['execution_context'] as Map?;
      b.writeln('  owner report: not tied to this id'
          '${ctx?['owner_report_recorded_at'] == null ? '' : ' (execution context: report recorded ${ctx!['owner_report_recorded_at']}, ${ctx['owner_report_relative_to_publication']} this publication)'}');
      b.writeln('  ChatGPT display: ${e['chatgpt_display']}  push: ${e['chatgpt_push']}');
    }
    final unreadable = audit['unreadable_delivery_records'] as List;
    if (unreadable.isNotEmpty) b.writeln('\nUnreadable delivery records (not audited): ${unreadable.join(', ')}');
    return b.toString();
  }
}
