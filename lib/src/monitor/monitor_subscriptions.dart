import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../mcp/subscription_registry.dart';
import 'monitor_state.dart';

const _maxBody = 64 * 1024;

/// `/monitor/api/subscriptions…`: the owner's view of event subscriptions and
/// event history. Reads are open to any Monitor session; every change needs
/// the authenticated owner (this Mac, or a relay session signed in with the
/// owner passphrase), the `subscriptions` action header and, for deletions,
/// the exact scope confirmation.
class MonitorSubscriptions {
  MonitorSubscriptions(this.service);
  final MonitorService service;

  SubscriptionRegistry? get registry => service.subscriptionRegistry;

  static bool isRemoteAction(String method, String path) =>
      method == 'POST' &&
      RegExp(
        r'^/monitor/api/subscriptions/(create|rename|enabled|conversation|destination|delete|clear-history)$',
      ).hasMatch(path);

  Future<void> handle(
    HttpRequest req,
    List<String> parts, {
    required bool owner,
  }) async {
    final reg = registry;
    if (reg == null) {
      return _json(req, 404, {'error': 'Subscriptions are not tracked.'});
    }
    final q = req.uri.queryParameters;
    if (req.method == 'GET') {
      if (parts.length == 1) return _json(req, 200, {...reg.list(), 'owner': owner});
      if (parts.length == 2 && parts[1] == 'history') {
        return _json(req, 200, _history(reg, q));
      }
      return _json(req, 404, {'error': 'not_found'});
    }
    if (req.method != 'POST' || parts.length != 2) {
      return _json(req, 405, {'error': 'GET or POST.'});
    }
    if (!owner) return _json(req, 403, {'error': 'owner_authentication_required'});
    final Object? body;
    try {
      final bytes = <int>[];
      await for (final chunk in req) {
        bytes.addAll(chunk);
        if (bytes.length > _maxBody) {
          return await _json(req, 413, {'error': 'Request too large.'});
        }
      }
      body = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    if (req.headers.value('x-bridge-monitor-action') != 'subscriptions' ||
        body is! Map) {
      return _json(req, 400, {
        'error': 'A subscription change needs its explicit owner action. Nothing was changed.',
      });
    }
    final b = body.cast<String, Object?>();
    final id = b['id'];
    final revision = b['revision'] is String ? b['revision'] as String : null;
    try {
      switch (parts[1]) {
        case 'create':
          return await _json(req, 200, await reg.create(
            name: b['name'],
            project: b['project'],
            events: b['events'],
            url: b['url'],
          ));
        case 'rename' when id is String:
          return await _json(req, 200, reg.rename(id, b['name'], revision));
        case 'enabled' when id is String && b['enabled'] is bool:
          return await _json(
            req,
            200,
            reg.setEnabled(id, b['enabled'] as bool, revision),
          );
        case 'conversation' when id is String:
          return await _json(req, 200, reg.setConversation(id, b, revision));
        case 'destination' when id is String:
          return await _json(
            req,
            200,
            await reg.changeDestination(id, b['url'], revision),
          );
        case 'delete':
          return await _delete(req, reg, b);
        case 'clear-history':
          final project = b['project'];
          if (b['confirm'] != 'clear-history') {
            return await _json(req, 400, {'error': 'Confirm clearing the display history.'});
          }
          return await _json(
            req,
            200,
            reg.clearHistory(project is String ? project : null),
          );
      }
      return await _json(req, 400, {'error': 'Unknown or incomplete subscription action.'});
    } on SubscriptionError catch (e) {
      return _json(req, switch (e.code) {
        'not_found' => 404,
        'stale' || 'duplicate' || 'platform_unsupported' => 409,
        'callback_failed' => 502,
        _ => 400,
      }, {
        'error': e.message,
        'code': e.code,
      });
    }
  }

  Future<void> _delete(
    HttpRequest req,
    SubscriptionRegistry reg,
    Map<String, Object?> b,
  ) async {
    final scope = b['scope'];
    final targets = b['targets'];
    if (scope is! Map || targets is! List || targets.isEmpty) {
      return _json(req, 400, {'error': 'Name the subscriptions and the scope to delete.'});
    }
    final kind = '${scope['kind']}';
    final project = scope['project'];
    if (!const ['selected', 'project', 'all'].contains(kind) ||
        (kind == 'project' && project is! String)) {
      return _json(req, 400, {'error': 'Unknown deletion scope.'});
    }
    final list = [
      for (final t in targets)
        if (t is Map && t['id'] is String)
          (id: t['id'] as String, revision: t['revision'] as String?),
    ];
    // The owner must confirm the exact number shown before deleting.
    if (list.length != targets.length || b['confirm'] != 'delete ${list.length}') {
      return _json(req, 400, {
        'error': 'Confirm the exact number of subscriptions you were shown.',
      });
    }
    return _json(
      req,
      200,
      reg.deleteMany(
        list,
        scopeKind: kind,
        scopeProject: project is String ? project : null,
      ),
    );
  }

  /// Recent events, each with its separate stages. Receipt by the
  /// conversation and a phone push are never known to the Bridge.
  Map<String, Object?> _history(SubscriptionRegistry reg, Map<String, String> q) {
    final limit = (int.tryParse(q['limit'] ?? '') ?? 100).clamp(1, 500);
    final records = reg.eventRecords(
      project: q['project'],
      subscription: q['subscription'],
      deliveryState: q['delivery'],
      includeCleared: q['include_cleared'] == '1',
      before: q['before'],
      limit: limit,
    );
    final names = {
      for (final s in reg.list()['subscriptions'] as List)
        (s as Map)['id']: s['name'],
    };
    final successors = <String, Execution>{};
    final planned = <String, Map?>{};
    for (final p in {for (final r in records) '${r['project_id']}'}) {
      for (final x in service.manager.recent(p, limit: 100000)) {
        final f = x.followsExecutionId;
        if (f != null) successors[f] = x;
      }
      planned[p] = service.automation?.read(p)['planned'] as Map?;
    }
    return {
      'events': [
        for (final r in records)
          _event(r, names, successors, planned['${r['project_id']}']),
      ],
      'limit': limit,
      'next_before': records.length == limit ? records.last['queued_at'] : null,
    };
  }

  Map<String, Object?> _event(
    Map<String, Object?> r,
    Map names,
    Map<String, Execution> successors,
    Map? plan,
  ) {
    final e = service.execution('${r['execution_id']}');
    final record = e == null ? null : service.completions?.read(e);
    final review = (record?['review'] as Map?) ?? const {};
    final report = record?['owner_report'] as Map?;
    final succ = e == null ? null : successors[e.id];
    final deliveries = [
      for (final d in ((r['deliveries'] as Map?) ?? const {}).entries)
        {
          'subscription_id': d.key,
          'subscription_name': names[d.key],
          'state': (d.value as Map)['state'],
          'attempts': (d.value as Map)['attempts'] ?? 0,
          'last_attempt_at': (d.value as Map)['last_attempt_at'],
          'delivered_at': (d.value as Map)['delivered_at'],
          'next_attempt_at': (d.value as Map)['next_attempt_at'],
          'http_status': (d.value as Map)['last_status'],
          'reason': (d.value as Map)['reason'] ?? (d.value as Map)['last_error'],
        },
    ];
    String delivery() {
      final s = deliveries.map((d) => d['state']).toSet();
      return s.contains('delivered')
          ? 'delivered'
          : s.contains('pending')
          ? 'pending'
          : s.contains('failed')
          ? 'failed'
          : s.contains('not_sent')
          ? 'not_sent'
          : 'none';
    }

    final reviewed = review['status'] != null && review['status'] != 'not_reviewed';
    final saved =
        plan != null && plan['follows_execution_id'] == r['execution_id'];
    return {
      'event_id': r['event_id'],
      'event_type': 'execution.completed',
      'kind': r['kind'] ?? 'completion',
      'project_id': r['project_id'],
      'execution_id': r['execution_id'],
      'completed_at': e?.finishedAt?.toIso8601String(),
      'published_at': r['queued_at'],
      'cleared': r['cleared'] == true,
      'deliveries': deliveries,
      'stages': {
        'event_delivery': {
          'state': delivery(),
          'detail': switch (delivery()) {
            'delivered' =>
              'The receiving endpoint answered HTTP 2xx. That is receipt by the endpoint only.',
            'pending' => 'Waiting for the next delivery attempt.',
            'failed' => 'Every attempt in the round failed.',
            'not_sent' =>
              'Not sent: the subscription was paused, ended or expired.',
            _ => 'No subscription was active when this event was published.',
          },
        },
        'conversation_receipt': {
          'state': 'unknown',
          'detail':
              'ChatGPT gives the Bridge no acknowledgement that a conversation received or showed the event, or that a push notification was sent.',
        },
        'review': {
          'state': e == null
              ? 'unknown'
              : isActive(e.state)
              ? 'not_finished'
              : reviewed
              ? '${review['status']}'
              : 'not_reviewed',
          'at': review['at'],
        },
        'next_assignment': {
          'state': saved
              ? 'saved'
              : succ != null
              ? 'successor_without_saved_plan'
              : 'none_recorded',
          'at': saved ? plan['at'] : null,
        },
        'successor': {
          'state': succ == null ? 'none' : 'launched',
          'execution_id': succ?.id,
          'at': succ?.createdAt.toIso8601String(),
        },
        'owner_report': {
          'state': report == null ? 'none' : 'recorded',
          'at': report?['recorded_at'] ?? report?['at'],
          'detail':
              'ChatGPT’s own statement that it posted a report. The Bridge cannot see the message or whether you read it.',
        },
      },
    };
  }

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', 'application/json; charset=utf-8')
      ..add(utf8.encode(jsonEncode(body)));
    await req.response.close();
  }
}
