import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'dart:io';
import 'dart:math';

import '../log.dart';
import '../security/secrets.dart';
import '../state_lock.dart';
import 'mcp_event_outbox.dart';
import 'mcp_events.dart';

/// The one authoritative registry of event subscriptions is
/// `state/mcp_events/subscriptions.json` ([McpEventSubscriptions]). Two kinds
/// of record live there:
///
/// * `chatgpt`: created by ChatGPT itself through `events/subscribe`. ChatGPT
///   owns the callback, the secret, the destination conversation and the
///   refresh schedule. The Bridge sees only the project filter, the callback
///   host and the lifecycle state.
/// * `bridge`: created by the owner in the Monitor for a webhook receiver the
///   owner runs. The Bridge owns the whole record and can change it.
///
/// Everything the owner adds to a ChatGPT subscription (a friendly name, a
/// conversation reference, a pause) is kept in a separate Bridge-side file,
/// `subscription_meta.json`, so a ChatGPT refresh never overwrites it. That
/// metadata is descriptive; it never changes where ChatGPT routes an event.
class SubscriptionError implements Exception {
  SubscriptionError(this.code, this.message);

  /// `invalid`, `not_found`, `stale`, `duplicate`, `platform_unsupported`,
  /// `callback_failed` or `outside_scope`.
  final String code;
  final String message;
  @override
  String toString() => message;
}

const bridgePrincipal = 'bridge-owner';
const supportedEventNames = allEventNames;

class SubscriptionRegistry {
  SubscriptionRegistry(
    this.stateDir, {
    required this.subscriptions,
    required this.outbox,
    required this.projectIds,
  }) {
    subscriptions.isPaused = isPaused;
  }

  final String stateDir;
  final McpEventSubscriptions subscriptions;
  final McpEventOutbox? outbox;
  final List<String> Function() projectIds;

  String get _metaPath => '$stateDir/mcp_events/subscription_meta.json';

  // ---- Bridge-side metadata -------------------------------------------

  Map<String, Object?> _meta() {
    final f = File(_metaPath);
    if (!f.existsSync()) return {};
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  Map<String, Map<String, Object?>> _section(Map<String, Object?> m, String k) =>
      {
        for (final e in ((m[k] as Map?) ?? const {}).entries)
          '${e.key}': (e.value as Map).cast<String, Object?>(),
      };

  void _mutateMeta(void Function(Map<String, Object?> m) change) =>
      StateLock.run('$_metaPath.lock', () {
        final m = _meta();
        change(m);
        final tmp = File('$_metaPath.tmp')
          ..parent.createSync(recursive: true)
          ..writeAsStringSync(jsonEncode(m));
        tmp.renameSync(_metaPath);
      });

  Map<String, Object?> _put(
    Map<String, Object?> m,
    String section,
    String id,
    Map<String, Object?>? value,
  ) {
    final s = ((m[section] as Map?) ?? {}).cast<String, Object?>();
    if (value == null) {
      s.remove(id);
    } else {
      s[id] = value;
    }
    m[section] = s;
    return m;
  }

  bool isPaused(String id) =>
      ((_meta()['paused'] as Map?) ?? const {}).containsKey(id);

  String _now() => subscriptions.now.toIso8601String();

  // ---- Listing ----------------------------------------------------------

  static final _chatUrl = RegExp(
    r'^https://(?:chatgpt\.com|chat\.openai\.com)/(?:g/[^/]+/)?c/([0-9a-fA-F-]{8,64})/?$',
  );
  static final _conversationId = RegExp(r'^[0-9a-fA-F-]{8,64}$');

  /// The delivery records per subscription id.
  Map<String, Map<String, Object?>> _deliveryIndex() {
    final index = <String, Map<String, Object?>>{};
    final dir = Directory('$stateDir/mcp_events/deliveries');
    if (!dir.existsSync()) return index;
    for (final f in dir.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      Map r;
      try {
        r = jsonDecode(f.readAsStringSync()) as Map;
      } catch (_) {
        continue;
      }
      for (final e in ((r['deliveries'] as Map?) ?? const {}).entries) {
        final v = (e.value as Map).cast<String, Object?>();
        final a = index.putIfAbsent(
          '${e.key}',
          () => {
            'delivered': 0,
            'failed': 0,
            'pending': 0,
            'not_sent': 0,
            'last': null,
          },
        );
        final st = '${v['state']}';
        a[st] = ((a[st] as int?) ?? 0) + 1;
        final at = '${v['last_attempt_at'] ?? v['delivered_at'] ?? r['queued_at']}';
        final last = a['last'] as Map?;
        if (last == null || _t(at).isAfter(_t(last['at']))) {
          a['last'] = {
            'at': at,
            'event_id': r['event_id'],
            'outcome': st,
            'attempts': v['attempts'] ?? 0,
            'reason': _reason(v),
          };
        }
      }
    }
    return index;
  }

  /// A short reason a delivery did not succeed, never a URL or secret.
  static String? _reason(Map v) {
    final st = v['state'];
    if (st == 'delivered') return null;
    final status = v['last_status'];
    final err = '${v['last_error'] ?? ''}';
    if (v['reason'] is String) return v['reason'] as String;
    if (status is int) {
      return status == 410
          ? 'HTTP 410: the receiver says the subscription is gone'
          : 'HTTP $status';
    }
    if (err.contains('Timeout')) return 'Network timeout';
    if (err.startsWith('dns')) return 'Receiver address did not resolve';
    if (err.startsWith('network')) return 'Network error';
    if (err.isNotEmpty) return err.length > 80 ? err.substring(0, 80) : err;
    return null;
  }

  static String fingerprint(String url) => sha256Hex(url).substring(0, 12);

  Map<String, Object?> _item(
    Map<String, Object?> s,
    Map<String, Object?> meta,
    Map<String, Map<String, Object?>> deliveries,
  ) {
    final id = '${s['id']}';
    final bridge = s['managed_by'] == 'bridge';
    final project = '${(s['arguments'] as Map?)?['project_id']}';
    final url = '${s['url']}';
    final uri = Uri.tryParse(url);
    final label = _section(meta, 'labels')[id];
    final paused = _section(meta, 'paused')[id];
    final dest = _section(meta, 'destinations')[id];
    final removed = _section(meta, 'removed')[id];
    final expires = DateTime.tryParse('${s['expires_at']}');
    final ended = s['state'] == 'gone' || s['state'] == 'unsubscribed';
    final expired =
        s['state'] == 'active' &&
        expires != null &&
        !expires.isAfter(subscriptions.now);
    final state = ended
        ? 'disconnected'
        : expired
        ? 'expired'
        : paused != null
        ? 'disabled'
        : 'enabled';
    final reason = switch (state) {
      'disconnected' =>
        s['state'] == 'gone'
            ? 'The receiver answered HTTP 410: it ended the subscription.'
            : 'ChatGPT unsubscribed (events/unsubscribe).',
      'expired' =>
        'The subscription lapsed; ChatGPT must refresh the same subscription.',
      'disabled' => 'Paused in the Monitor. Nothing is delivered.',
      _ => null,
    };
    final chatUrl = '${dest?['conversation_url'] ?? ''}';
    final chatMatch = _chatUrl.firstMatch(chatUrl);
    final conversationId =
        (dest?['conversation_id'] as String?) ?? chatMatch?.group(1);
    final entered =
        dest != null &&
        (dest['conversation_name'] != null ||
            dest['conversation_id'] != null ||
            dest['conversation_url'] != null ||
            dest['task_id'] != null);
    final agg = deliveries[id];
    final last = agg?['last'] as Map?;
    final created = DateTime.tryParse('${s['created_at']}');
    final removedAt = DateTime.tryParse('${removed?['at']}');
    final item = <String, Object?>{
      'id': id,
      'name': label?['name'] ?? _defaultName(s, project),
      'name_source': label == null ? 'default' : 'owner',
      'managed_by': bridge ? 'bridge' : 'chatgpt',
      'project_id': project,
      'events': [s['name']],
      'state': state,
      'state_reason': reason,
      'created_at': s['created_at'],
      'refreshed_at': s['refreshed_at'],
      'expires_at': s['expires_at'],
      'verified_at': s['verified_at'],
      'paused_at': paused?['at'],
      'destination': {
        'kind': bridge ? 'webhook' : 'chatgpt_callback',
        'host': uri?.host,
        'fingerprint': fingerprint(url),
        'callback_verified': s['verified_at'] != null,
        'conversation_name': dest?['conversation_name'],
        'conversation_id': conversationId,
        'conversation_url': chatMatch == null ? null : chatUrl,
        'open_chat_url': chatMatch == null ? null : chatUrl,
        'conversation_entered_at': dest?['entered_at'],
        'status': bridge
            ? 'verified'
            : entered
            ? 'owner_entered'
            : 'unknown',
        'status_text': bridge
            ? 'Callback answered the Bridge’s signed challenge.'
            : entered
            ? 'Conversation entered by you. Descriptive only: the Bridge cannot confirm ChatGPT routes events there.'
            : 'The Bridge does not know which conversation receives this. ChatGPT does not tell it.',
      },
      'last_delivery': last,
      'routing': _routing(
        id: id,
        project: project,
        bridge: bridge,
        s: s,
        uri: uri,
        dest: dest,
        conversationId: conversationId,
        chatUrl: chatMatch == null ? null : chatUrl,
        last: last,
        state: state,
      ),
      'delivery_counts': {
        for (final k in ['delivered', 'failed', 'pending', 'not_sent'])
          k: agg?[k] ?? 0,
      },
      'reappeared_after_removal':
          removedAt != null && created != null && created.isAfter(removedAt),
      'capabilities': {
        'rename': true,
        'toggle': true,
        'delete': true,
        'change_destination': bridge,
        'change_destination_reason': bridge
            ? null
            : 'ChatGPT owns this subscription’s destination. The Bridge cannot reassign it; change it in ChatGPT.',
        'edit_conversation_reference': true,
        'platform_note': bridge
            ? 'Managed by the Bridge: every operation here is real.'
            : 'Managed by ChatGPT. Pause and Remove act only on the Bridge’s side: they stop delivery from here, but the task in ChatGPT is untouched and may subscribe again.',
      },
    };
    item['revision'] = sha256Hex(
      canonicalJson({
        for (final k in [
          'state',
          'refreshed_at',
          'expires_at',
          'verified_at',
          'paused_at',
          'name',
        ])
          k: item[k],
        'dest': (item['destination'] as Map)['fingerprint'],
        'conv': dest,
      }),
    ).substring(0, 16);
    return item;
  }

  /// Where events for this subscription are known to go, with how each fact is known. Facts are kept apart and none is
  /// upgraded: the callback address is what ChatGPT registered; a task or chat the owner typed is descriptive only; the
  /// Bridge is never told which ChatGPT task or conversation receives an event, so no task or conversation metadata is
  /// ever verified; an endpoint answering the Bridge is not receipt by a chat; and push delivery is unknown. No supported
  /// platform operation moves a subscription's destination, so none is attempted (no challenge is sent to a chat page,
  /// no browser injection, no undocumented ChatGPT API).
  Map<String, Object?> _routing({
    required String id,
    required String project,
    required bool bridge,
    required Map<String, Object?> s,
    required Uri? uri,
    required Map<String, Object?>? dest,
    required String? conversationId,
    required String? chatUrl,
    required Map? last,
    required String state,
  }) {
    final entered = dest != null && (dest['task_id'] != null || dest['conversation_id'] != null || dest['conversation_url'] != null || dest['conversation_name'] != null);
    final lastState = last == null ? null : '${last['outcome']}';
    final routing = <String, Object?>{
      'callback_endpoint': {
        'kind': bridge ? 'bridge_webhook' : 'chatgpt_callback',
        'host': uri?.host,
        'fingerprint': fingerprint('${s['url']}'),
        'registered_at': s['created_at'],
        'last_refreshed_at': s['refreshed_at'],
        'verified_at': s['verified_at'],
        'provenance': bridge ? 'registered_by_bridge' : 'registered_by_chatgpt',
      },
      'owner_entered_reference': {
        'present': entered,
        'task_id': dest?['task_id'],
        'conversation_id': conversationId,
        'conversation_name': dest?['conversation_name'],
        'conversation_url': chatUrl,
        'entered_at': dest?['entered_at'],
        'provenance': entered ? 'owner_entered_unverified' : 'none',
        'note': 'Descriptive only. Entering or editing it does not move, bind or test any ChatGPT task.',
      },
      'verified_task_metadata': {
        'available': false,
        'note': 'MCP Events gives the Bridge a callback address and secret only. ChatGPT supplies no task or conversation identity, so none is verified.',
      },
      'endpoint_acceptance': {
        'state': lastState ?? 'none_recorded',
        'at': last?['at'],
        'meaning': 'The callback endpoint accepted (or did not accept) the Bridge\'s post. It is not receipt by a chat.',
      },
      'chat_receipt': 'unknown',
      'push_delivery': 'unknown',
      'rebind': {
        'supported': bridge,
        'reason': bridge
            ? 'A Bridge webhook can be re-pointed; the new receiver must answer a signed challenge first.'
            : 'No supported platform operation moves a ChatGPT subscription\'s destination. Renaming it here, entering a chat address or task ID, or changing prompt wording does not rebind the ChatGPT task. To deliver to a different chat: in that chat ask ChatGPT to create the automation there (it subscribes again with its own callback), then edit or delete the old task in ChatGPT yourself. The ChatGPT automation update tool offers no destination field, and the Bridge never creates, deletes, disables or retargets a ChatGPT task.',
      },
    };
    final ref = routing['owner_entered_reference'] as Map;
    routing['diagnostic'] = [
      'Bridge subscription routing diagnostic',
      'subscription: $id',
      'project: $project',
      'event: ${(s['name'])}',
      'state: $state',
      'callback: ${uri?.host ?? 'unknown host'} (fingerprint ${fingerprint('${s['url']}')}), registered by ${bridge ? 'the Bridge' : 'ChatGPT'}',
      'registered: ${s['created_at']}; last refreshed: ${s['refreshed_at']}; expires: ${s['expires_at']}',
      'ChatGPT automation (task) ID: ${ref['task_id'] ?? 'not known to the Bridge'}${ref['task_id'] == null ? '' : ' (owner-entered, unverified${ref['entered_at'] == null ? '' : ' at ${ref['entered_at']}'})'}',
      'known chat reference: ${ref['conversation_id'] ?? 'not known to the Bridge'}${ref['conversation_id'] == null ? '' : ' (owner-entered, unverified)'}',
      'last endpoint result: ${lastState ?? 'none'}${last?['at'] == null ? '' : ' at ${last!['at']}'}',
      'chat receipt: unknown; push delivery: unknown',
      'destination change: ${bridge ? 'supported for Bridge webhooks' : 'not supported by the platform; edit or recreate the task in ChatGPT'}',
    ].join('\n');
    return routing;
  }

  static String _defaultName(Map<String, Object?> s, String project) =>
      s['managed_by'] == 'bridge'
      ? 'Bridge webhook · $project'
      : 'ChatGPT Work · $project';

  /// Likely duplicates, from project, event filter and destination identity.
  /// Equal names never count.
  static void markDuplicates(List<Map<String, Object?>> items) {
    final live = items.where((i) => i['state'] != 'disconnected').toList();
    for (final i in items) {
      i['duplicates'] = <Object?>[];
      i['duplicate_kind'] = null;
    }
    String events(Map i) => ((i['events'] as List).map((e) => '$e').toList()..sort()).join(',');
    for (final a in live) {
      final ad = a['destination'] as Map;
      for (final b in live) {
        if (identical(a, b) || a['project_id'] != b['project_id']) continue;
        if (events(a) != events(b)) continue;
        final bd = b['destination'] as Map;
        final sameCallback = ad['fingerprint'] == bd['fingerprint'];
        final sameChat =
            ad['conversation_id'] != null &&
            ad['conversation_id'] == bd['conversation_id'];
        final kind = sameCallback || sameChat
            ? 'same_destination'
            : 'same_project_events';
        (a['duplicates'] as List).add({'id': b['id'], 'kind': kind});
        if (a['duplicate_kind'] != 'same_destination') {
          a['duplicate_kind'] = kind;
        }
      }
    }
  }

  /// Every subscription the Bridge can identify, newest first.
  Map<String, Object?> list() {
    final meta = _meta();
    final index = _deliveryIndex();
    final items = [
      for (final s in subscriptions.all()) _item(s, meta, index),
    ]..sort((a, b) => _t(b['created_at']).compareTo(_t(a['created_at'])));
    markDuplicates(items);
    return {
      'subscriptions': items,
      'projects': projectIds(),
      'event_types': [
        for (final d in eventDefinitions(projectIds()))
          {
            'name': d['name'],
            'description': d['name'] == executionCompleted
                ? 'A Claude Code execution finished and its evidence is final. Also sent once more after a review is recorded, to continue the cycle.'
                : '${d['description']}'.split('\n').first,
          },
      ],
      'platform': platformBoundary,
      'removed': [
        for (final e in _section(meta, 'removed').entries)
          {'id': e.key, ...e.value},
      ],
    };
  }

  /// What the Bridge can and cannot do, stated once for the Monitor.
  static const platformBoundary = <String, Object?>{
    'chatgpt': {
      'create': false,
      'rename_in_chatgpt': false,
      'reassign_destination': false,
      'delete_in_chatgpt': false,
      'pause_in_bridge': true,
      'remove_from_bridge': true,
      'notification_acknowledgement': false,
      'explanation':
          'A ChatGPT subscription is created by ChatGPT: its task calls events/subscribe with a callback address and signing secret that only ChatGPT holds, and it chooses the Work chat that receives events. The MCP Events protocol gives the Bridge no operation to create, edit, move or delete that task, and no acknowledgement that a message was seen or pushed. The Bridge only learns of it when ChatGPT subscribes or refreshes.',
      'owner_flow': [
        'To add one: open the Work chat that should receive events and ask ChatGPT to subscribe to the AI Bridge event execution.completed for the project. It appears here after ChatGPT subscribes.',
        'To change its chat or instructions: use the task’s own editor in ChatGPT. Do not create a second subscription as a workaround.',
        'To end it for good: delete the task in ChatGPT. Pause or Remove here stops delivery from the Bridge now, but ChatGPT may subscribe again on its next refresh.',
      ],
    },
    'bridge': {
      'create': true,
      'rename': true,
      'toggle': true,
      'change_destination': true,
      'delete': true,
      'explanation':
          'You can add a Bridge webhook subscription for a receiver you run. The Bridge sends the same signed execution.completed event and verifies the address with a signed challenge first. It is not a ChatGPT conversation.',
    },
  };

  // ---- Mutations ----------------------------------------------------------

  Map<String, Object?> _require(String id, String? revision) {
    final s = subscriptions.byId(id);
    if (s == null) {
      throw SubscriptionError('not_found', 'That subscription no longer exists.');
    }
    final item = _item(s, _meta(), const {});
    if (revision != null && revision != item['revision']) {
      throw SubscriptionError(
        'stale',
        'The subscription changed since you loaded it. Reload and review it before acting.',
      );
    }
    return s;
  }

  static String _cleanName(Object? v) {
    final n = '${v ?? ''}'.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (n.isEmpty || n.length > 80 || n.contains(RegExp(r'[\u0000-\u001f]'))) {
      throw SubscriptionError('invalid', 'Give a name of 1 to 80 characters.');
    }
    return n;
  }

  Map<String, Object?> rename(String id, Object? name, String? revision) {
    _require(id, revision);
    final n = _cleanName(name);
    _mutateMeta(
      (m) => _put(m, 'labels', id, {'name': n, 'updated_at': _now()}),
    );
    return {'id': id, 'name': n};
  }

  Map<String, Object?> setEnabled(String id, bool enabled, String? revision) {
    final s = _require(id, revision);
    if (s['state'] == 'gone' || s['state'] == 'unsubscribed') {
      throw SubscriptionError(
        'invalid',
        'This subscription is disconnected. It can only be removed; ChatGPT must subscribe again.',
      );
    }
    _mutateMeta(
      (m) => _put(
        m,
        'paused',
        id,
        enabled ? null : {'at': _now(), 'by': 'monitor-owner'},
      ),
    );
    return {'id': id, 'enabled': enabled};
  }

  /// Owner-entered, descriptive conversation reference.
  Map<String, Object?> setConversation(
    String id,
    Map<String, Object?> input,
    String? revision,
  ) {
    _require(id, revision);
    final name = '${input['conversation_name'] ?? ''}'.trim();
    final cid = '${input['conversation_id'] ?? ''}'.trim();
    final url = '${input['conversation_url'] ?? ''}'.trim();
    final match = url.isEmpty ? null : _chatUrl.firstMatch(url);
    if (url.isNotEmpty && match == null) {
      throw SubscriptionError(
        'invalid',
        'Use a chatgpt.com conversation address such as https://chatgpt.com/c/<id>.',
      );
    }
    if (cid.isNotEmpty && !_conversationId.hasMatch(cid)) {
      throw SubscriptionError('invalid', 'That is not a conversation ID.');
    }
    if (match != null && cid.isNotEmpty && match.group(1) != cid) {
      throw SubscriptionError(
        'invalid',
        'The conversation ID does not match the address.',
      );
    }
    if (name.length > 120) {
      throw SubscriptionError('invalid', 'Keep the conversation name under 120 characters.');
    }
    final taskId = '${input['task_id'] ?? ''}'.trim();
    if (taskId.isNotEmpty && !_conversationId.hasMatch(taskId)) {
      throw SubscriptionError('invalid', 'That is not a ChatGPT task ID (letters, digits and dashes).');
    }
    final empty = name.isEmpty && cid.isEmpty && url.isEmpty && taskId.isEmpty;
    _mutateMeta(
      (m) => _put(
        m,
        'destinations',
        id,
        empty
            ? null
            : {
                if (name.isNotEmpty) 'conversation_name': name,
                if (cid.isNotEmpty || match != null)
                  'conversation_id': cid.isNotEmpty ? cid : match!.group(1),
                if (url.isNotEmpty) 'conversation_url': url,
                // Descriptive only: nothing here is read from ChatGPT or changes where it delivers.
                if (taskId.isNotEmpty) 'task_id': taskId,
                'entered_at': _now(),
              },
      ),
    );
    return {'id': id, 'cleared': empty};
  }

  /// Bridge-managed only: the receiver is verified with a signed challenge.
  Future<Map<String, Object?>> create({
    required Object? name,
    required Object? project,
    required Object? events,
    required Object? url,
  }) async {
    final label = _cleanName(name);
    if (project is! String || !projectIds().contains(project)) {
      throw SubscriptionError('invalid', 'Choose one of the approved projects.');
    }
    if (events is! List ||
        events.isEmpty ||
        events.any((e) => !supportedEventNames.contains(e))) {
      throw SubscriptionError(
        'invalid',
        'Choose at least one supported event: ${supportedEventNames.join(', ')}.',
      );
    }
    final address = '${url ?? ''}'.trim();
    final problem = McpEventSubscriptions.callbackProblemOf(address);
    if (problem != null) {
      throw SubscriptionError('invalid', 'The receiver address is not usable: $problem.');
    }
    final existing = [
      for (final s in subscriptions.all())
        if (s['managed_by'] == 'bridge' &&
            s['state'] == 'active' &&
            s['url'] == address &&
            (s['arguments'] as Map?)?['project_id'] == project)
          s,
    ];
    if (existing.isNotEmpty) {
      throw SubscriptionError(
        'duplicate',
        'A Bridge subscription for this project already delivers to that receiver (${existing.first['id']}).',
      );
    }
    final rng = Random.secure();
    final secret =
        'whsec_${base64.encode([for (var i = 0; i < 32; i++) rng.nextInt(256)])}';
    final id = 'bsub_${[for (var i = 0; i < 6; i++) rng.nextInt(256).toRadixString(16).padLeft(2, '0')].join()}';
    final failure = await subscriptions.verifyCallback(id, address, secret);
    if (failure != null) {
      throw SubscriptionError(
        'callback_failed',
        'The receiver did not answer the signed challenge ($failure). Nothing was created.',
      );
    }
    final now = _now();
    subscriptions.put({
      'id': id,
      'principal': bridgePrincipal,
      'managed_by': 'bridge',
      'name': events.first,
      'arguments': {'project_id': project},
      'url': address,
      'secret': secret,
      'state': 'active',
      'created_at': now,
      'refreshed_at': now,
      'expires_at': null,
      'verified_at': now,
    });
    _mutateMeta((m) => _put(m, 'labels', id, {'name': label, 'updated_at': now}));
    log('Subscriptions: Bridge subscription $id created for $project.');
    final hook = subscriptions.onActivated;
    if (hook != null) hook(project);
    // Shown once. The Bridge never displays a signing secret again.
    return {'id': id, 'name': label, 'signing_secret': secret};
  }

  Future<Map<String, Object?>> changeDestination(
    String id,
    Object? url,
    String? revision,
  ) async {
    final s = _require(id, revision);
    if (s['managed_by'] != 'bridge') {
      throw SubscriptionError(
        'platform_unsupported',
        'ChatGPT owns this subscription’s destination and the MCP Events protocol offers the Bridge no way to change it. Change it in ChatGPT; you can record the chat here as a description.',
      );
    }
    final address = '${url ?? ''}'.trim();
    final problem = McpEventSubscriptions.callbackProblemOf(address);
    if (problem != null) {
      throw SubscriptionError('invalid', 'The receiver address is not usable: $problem.');
    }
    final failure = await subscriptions.verifyCallback(
      id,
      address,
      '${s['secret']}',
    );
    if (failure != null) {
      throw SubscriptionError(
        'callback_failed',
        'The new receiver did not answer the signed challenge ($failure). The destination was not changed.',
      );
    }
    try {
      subscriptions.put(
        {...s, 'url': address, 'verified_at': _now(), 'refreshed_at': _now()},
        expect: s,
        check: true,
      );
    } on StateError catch (e) {
      throw SubscriptionError('stale', e.message);
    }
    return {'id': id};
  }

  /// Deletes each selected subscription independently. [scope] is checked on
  /// the server: with a project scope, any id outside it is refused.
  Map<String, Object?> deleteMany(
    List<({String id, String? revision})> targets, {
    required String scopeKind,
    String? scopeProject,
  }) {
    final results = <Map<String, Object?>>[];
    for (final t in targets) {
      try {
        final s = _require(t.id, t.revision);
        final project = '${(s['arguments'] as Map?)?['project_id']}';
        if (scopeKind == 'project' && project != scopeProject) {
          throw SubscriptionError(
            'outside_scope',
            'Belongs to $project, outside the project you are deleting from.',
          );
        }
        final chatgpt = s['managed_by'] != 'bridge';
        final ended = s['state'] == 'gone' || s['state'] == 'unsubscribed';
        final name = _item(s, _meta(), const {})['name'];
        if (!subscriptions.remove(t.id)) {
          throw SubscriptionError('not_found', 'Already removed.');
        }
        _mutateMeta((m) {
          for (final k in ['labels', 'paused', 'destinations']) {
            _put(m, k, t.id, null);
          }
          // A tombstone keeps what the entry was, so deleting a disconnected record never destroys the ability to say what
          // it routed: the event, the state it was in, when it was created and ended, and a one-way destination identity
          // (host and a hash of the address; the address and secret are never kept).
          final address = '${s['url']}';
          _put(m, 'removed', t.id, {
            'at': _now(),
            'project_id': project,
            'name': name,
            'managed_by': chatgpt ? 'chatgpt' : 'bridge',
            'event': s['name'],
            'state_before': s['state'],
            'created_at': s['created_at'],
            'ended_at': s['ended_at'],
            'principal': s['principal'],
            'destination': {'host': Uri.tryParse(address)?.host, 'address_sha256': sha256.convert(utf8.encode(address)).toString().substring(0, 16)},
          });
        });
        log('Subscriptions: ${t.id} removed by the owner.');
        results.add({
          'id': t.id,
          'ok': true,
          'note': chatgpt && !ended
              ? 'Removed from the Bridge. The ChatGPT task still exists and may subscribe again.'
              : 'Removed.',
        });
      } on SubscriptionError catch (e) {
        results.add({'id': t.id, 'ok': false, 'code': e.code, 'error': e.message});
      }
    }
    return {
      'results': results,
      'removed': results.where((r) => r['ok'] == true).length,
      'failed': results.where((r) => r['ok'] != true).length,
    };
  }

  // ---- Event history -------------------------------------------------------

  static DateTime _t(Object? v) =>
      DateTime.tryParse('$v') ?? DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  String _clearKey(String? project) => project == null ? 'all' : 'project:$project';

  /// Newest-first delivery records, after the owner's display clearing.
  List<Map<String, Object?>> eventRecords({
    String? project,
    String? subscription,
    String? deliveryState,
    bool includeCleared = false,
    String? before,
    int limit = 100,
  }) {
    final dir = Directory('$stateDir/mcp_events/deliveries');
    if (!dir.existsSync()) return [];
    final cleared = _section(_meta(), 'cleared');
    final all = <Map<String, Object?>>[];
    for (final f in dir.listSync().whereType<File>()) {
      if (!f.path.endsWith('.json')) continue;
      Map<String, Object?> r;
      try {
        r = (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
      } catch (_) {
        continue;
      }
      final p = '${r['project_id']}';
      if (project != null && p != project) continue;
      final queued = '${r['queued_at']}';
      if (before != null && !_t(queued).isBefore(_t(before))) continue;
      final hidden = [
        cleared['all']?['at'],
        cleared[_clearKey(p)]?['at'],
      ].whereType<String>().any((at) => !_t(queued).isAfter(_t(at)));
      if (hidden && !includeCleared) continue;
      final d = ((r['deliveries'] as Map?) ?? const {}).cast<String, Object?>();
      if (subscription != null && !d.containsKey(subscription)) continue;
      if (deliveryState != null &&
          !d.entries.any(
            (e) =>
                (subscription == null || e.key == subscription) &&
                (e.value as Map)['state'] == deliveryState,
          )) {
        continue;
      }
      all.add({...r, 'cleared': hidden});
    }
    all.sort((a, b) => _t(b['queued_at']).compareTo(_t(a['queued_at'])));
    return all.take(limit).toList();
  }

  /// Hides history up to now from the display. No delivery record, execution
  /// evidence, review or successor link is deleted or changed.
  Map<String, Object?> clearHistory(String? project) {
    if (project != null && !projectIds().contains(project)) {
      throw SubscriptionError('invalid', 'Unknown project.');
    }
    final at = _now();
    _mutateMeta((m) => _put(m, 'cleared', _clearKey(project), {'at': at}));
    return {
      'cleared_before': at,
      'scope': project ?? 'all projects',
      'deleted': 0,
      'preserved':
          'Delivery records, execution evidence, reviews and successor protection are unchanged. Use “Show cleared” to see them.',
    };
  }
}
