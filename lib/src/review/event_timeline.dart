import 'dart:convert';
import 'dart:io';
import '../execution/execution.dart';

/// Separate, labelled timestamps for one execution's completion workflow.
///
/// Machine-readable values are ISO-8601 UTC. Human-readable values are America/Los_Angeles with date and zone
/// abbreviation (PST or PDT, by the United States daylight-saving rules). Each timestamp keeps its own provenance and none
/// stands in for another: a delivery that an endpoint accepted over HTTP is not ChatGPT's receipt, an event publication is
/// not a delivery, and the Bridge has no way to observe when ChatGPT received or displayed anything.
bool pacificDaylightTime(DateTime utc) {
  final u = utc.toUtc();
  int sunday(int month, int nth) {
    var seen = 0;
    for (var d = 1;; d++) {
      if (DateTime.utc(u.year, month, d).weekday == DateTime.sunday && ++seen == nth) return d;
    }
  }

  // 02:00 PST (10:00 UTC) on the second Sunday of March until 02:00 PDT (09:00 UTC) on the first Sunday of November.
  final starts = DateTime.utc(u.year, 3, sunday(3, 2), 10);
  final ends = DateTime.utc(u.year, 11, sunday(11, 1), 9);
  return !u.isBefore(starts) && u.isBefore(ends);
}

const _months = ['January', 'February', 'March', 'April', 'May', 'June', 'July', 'August', 'September', 'October', 'November', 'December'];

/// "November 3, 2026, 10:47:30 AM PST", or only the time when [date] is false.
String pacificDisplay(DateTime utc, {bool date = true, bool zone = true}) {
  final dst = pacificDaylightTime(utc);
  final local = utc.toUtc().subtract(Duration(hours: dst ? 7 : 8));
  final hour = local.hour % 12 == 0 ? 12 : local.hour % 12;
  String two(int v) => v.toString().padLeft(2, '0');
  final time = '$hour:${two(local.minute)}:${two(local.second)} ${local.hour < 12 ? 'AM' : 'PM'}';
  return '${date ? '${_months[local.month - 1]} ${local.day}, ${local.year}, ' : ''}$time${zone ? ' ${dst ? 'PDT' : 'PST'}' : ''}';
}

String _pacificDay(DateTime utc) => pacificDisplay(utc, zone: false).split(', ').take(2).join(', ');

Map<String, Object?>? _json(String path) {
  try {
    return (jsonDecode(File(path).readAsStringSync()) as Map).cast<String, Object?>();
  } catch (_) {
    return null;
  }
}

DateTime? _t(Object? v) => v is String ? DateTime.tryParse(v)?.toUtc() : null;

Map<String, Object?> _item(String key, String label, DateTime? at, String source, {String? note}) => {
  'key': key,
  'label': label,
  'at': at?.toIso8601String(),
  'local': at == null ? null : pacificDisplay(at),
  'source': source,
  'note': ?note,
};

/// The completion workflow's timestamps for [e]. [record] is its completion record, [successors] the executions that follow
/// it, [proposals] the project's saved assignment proposals, and [projectName] the display name used in the opening sentence.
Map<String, Object?> eventTimeline({
  required Execution e,
  required String stateDir,
  required String projectName,
  Map<String, Object?>? record,
  Iterable<Execution> successors = const [],
  Iterable<Map> proposals = const [],
}) {
  final eventId = 'evt-${e.id}';
  final event = _json('$stateDir/completion_events/$eventId.json');
  final delivery = _json('$stateDir/mcp_events/deliveries/$eventId.json');
  final claim = _json('$stateDir/chatgpt_handoff/claims/${e.id}.json');
  final review = record?['review'] as Map?;
  final published = _t((event?['published'] as Map?)?['at']) ?? _t(delivery?['queued_at']) ?? _t(event?['created_at']);
  final claimedAt = _t(claim?['claimed_at']);
  final reportAt = _t((record?['owner_report'] as Map?)?['recorded_at']);
  final deliveries = ((delivery?['deliveries'] as Map?) ?? const {}).entries.where((x) => x.value is Map).toList();
  final accepted = [for (final d in deliveries) ?_t((d.value as Map)['delivered_at'])]..sort();
  final firstAttempt = [for (final d in deliveries) ?_t((d.value as Map)['last_attempt_at'])]..sort();
  final fetchedAt = _t(event?['last_fetch_at']);
  final acknowledged = _t(event?['acknowledged_at']);
  final first = successors.isEmpty ? null : successors.first;
  final proposal = proposals.where((p) => p['follows_execution_id'] == e.id).firstOrNull;
  final plannedAt = proposal == null ? null : _t(proposal['at']);
  final items = [
    _item('execution_started', 'Task started', e.startedAt?.toUtc(), 'execution record'),
    _item('execution_finished', 'Task finished', e.finishedAt?.toUtc(), 'execution record'),
    _item('event_published', 'Completion event published', published, 'completion event record', note: 'The Bridge made the event available; this is not a delivery or ChatGPT receipt.'),
    _item('delivery_last_attempt', 'Latest webhook delivery attempt', firstAttempt.isEmpty ? null : firstAttempt.last, 'delivery record', note: 'An HTTP attempt to the registered endpoint.'),
    _item('endpoint_accepted', 'Webhook endpoint accepted the delivery', accepted.isEmpty ? null : accepted.first, 'delivery record', note: 'The endpoint answered with a success status. This is not proof that ChatGPT received or displayed it.'),
    _item('evidence_fetched', 'Bridge evidence last fetched by an authenticated caller', fetchedAt, 'completion event record'),
    _item('event_acknowledged', 'Completion event acknowledged', acknowledged, 'completion event record', note: event?['acknowledged_by'] == null ? null : 'by ${event!['acknowledged_by']}'),
    _item('review_began', 'Independent review began', claimedAt, 'review claim', note: 'When a reviewer first claimed the execution.'),
    _item('review_recorded', 'Independent review recorded', _t(review?['at']), 'completion record'),
    _item('proposal_created', 'Next assignment proposal saved', plannedAt, 'planned assignment'),
    _item('successor_queued', 'Successor queued', first?.createdAt.toUtc(), 'successor execution record'),
    _item('successor_started', 'Successor process started', first?.startedAt?.toUtc(), 'successor execution record'),
    _item('owner_report_recorded', 'Owner report recorded', reportAt, 'completion record', note: 'ChatGPT stated it posted a report; the owner\'s receipt is unknown.'),
  ];
  String? at(String key) => items.firstWhere((i) => i['key'] == key)['local'] as String?;
  DateTime? raw(String key) => _t(items.firstWhere((i) => i['key'] == key)['at']);
  String sameDay(String key, DateTime anchor) {
    final v = raw(key);
    if (v == null) return 'unknown';
    return _pacificDay(v) == _pacificDay(anchor) ? pacificDisplay(v, date: false, zone: false) : pacificDisplay(v);
  }

  final anchor = published ?? e.finishedAt?.toUtc();
  final opening = anchor == null
      ? '$projectName completion — event publication time unknown.'
      : '$projectName completion — event published ${pacificDisplay(anchor)}; task finished ${sameDay('execution_finished', anchor)}; independent review began ${sameDay('review_began', anchor)}.';
  return {
    'timezone': 'America/Los_Angeles',
    'machine_format': 'ISO-8601 UTC',
    'items': items,
    'delivery': {
      'subscriptions': [
        for (final d in deliveries)
          {
            'subscription': d.key,
            'attempts': (d.value as Map)['attempts'],
            'last_attempt_at': (d.value as Map)['last_attempt_at'],
            'last_status': (d.value as Map)['last_status'],
            'endpoint_accepted_at': (d.value as Map)['delivered_at'],
          },
      ],
      'note': 'endpoint_accepted_at is the registered endpoint\'s HTTP acceptance, not ChatGPT\'s receipt.',
    },
    'chatgpt_receipt': {
      'at': null,
      'status': 'unknown',
      'note': 'The Bridge cannot observe when ChatGPT received or displayed an event, and cannot control how ChatGPT labels its own messages.',
    },
    'report_opening': opening,
    'report_opening_note': 'Use this sentence to open a completion report. Publication is never described as receipt; an unavailable time reads "unknown".',
    'missing': [for (final i in items) if (i['at'] == null) i['key']],
    'known_local': {for (final i in items) if (at('${i['key']}') != null) '${i['key']}': at('${i['key']}')},
  };
}
