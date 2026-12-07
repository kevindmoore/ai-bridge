import '../state_file.dart';
import 'dart:async';
import 'dart:convert';

import '../log.dart';
import '../security/secrets.dart';
import '../state_lock.dart';
import 'webhook_transport.dart';

/// The one event this bridge publishes (MCP Events, protocol 2026-07-28).
const executionCompleted = 'execution.completed';

/// The stopping points that need the owner or end the work: derived from persisted state by `StoppingPoints`, never
/// from screen text. Ordinary progress (milestones, tool calls, status changes, routine authorized corrections)
/// publishes nothing.
const ownerDecisionRequired = 'owner.decision_required';
const workBlocked = 'work.blocked';
const workFailed = 'work.failed';
const automationStopped = 'automation.stopped';
const workEnded = 'work.ended';
const stoppingPointEvents = [
  ownerDecisionRequired,
  workBlocked,
  workFailed,
  automationStopped,
  workEnded,
];

/// Durable one-time transitions (`TransitionEvents`): an owner decision was recorded; a Claude Code execution actually
/// started. Neither is a condition that stays current, so neither is replayed to a later subscription.
const ownerDecisionRecorded = 'owner.decision_recorded';
const workStarted = 'work.started';
const transitionEvents = [ownerDecisionRecorded, workStarted];
const allEventNames = [
  executionCompleted,
  ...stoppingPointEvents,
  ...transitionEvents,
];

/// A JSON-RPC error with a protocol code (not a tool error).
class McpProtocolError implements Exception {
  McpProtocolError(this.code, this.message, [this.data]);
  final int code;
  final String message;
  final Map<String, Object?>? data;
}

/// `CallbackEndpointError` (MCP Events).
const callbackEndpointError = -32015;

/// Lifetime when ChatGPT asks for none in particular, and the minimum
/// granted (so refreshes are not excessive). `ttlMs: null` asks for no
/// expiry and is granted as such.
const defaultSubscriptionTtl = Duration(days: 7);
const minimumSubscriptionTtl = Duration(hours: 1);

/// A verified callback is not challenged again for the same principal
/// and URL within this period (repeated subscribe/refresh requests).
const verificationCacheFor = Duration(hours: 24);

/// `events/list`: the completion event, filterable by project.
List<Map<String, Object?>> eventDefinitions(List<String> projectIds) => [
  ..._completionDefinition(projectIds),
  ...stoppingPointDefinitions(projectIds),
  ...transitionDefinitions(projectIds),
];

List<Map<String, Object?>> _completionDefinition(List<String> projectIds) => [
  {
    'name': executionCompleted,
    'description':
        'A Claude Code execution in the given project finished and the '
        'Bridge finalized its evidence (diff, tests, errors). To review it, '
        'call get_pending_handoff with this project_id and source '
        '"mcp_event": it claims the review and returns a review_token, or '
        'says to wait because another path is reviewing. Read the evidence '
        'with get_completion_event (the event_id) and get_review_evidence, '
        'and record the decision with set_review_status. Then persist a '
        'complete next/correction proposal with propose_next_assignment; '
        'launch its proposal_id only under explicit project authority. '
        'An owner-approved proposal waits for the owner, never an event '
        'run granting itself approval. Two messages, not one: the moment '
        'this event arrives (before any tool call and before any next '
        'assignment is written) tell the owner in the chat "I\'ve received '
        'the completion notice. I\'m reviewing the result and evaluating '
        'the next steps."; after the independent evaluation report the '
        'verdict, the evidence, the limitations and the next action. The '
        'Bridge cannot confirm that either message was displayed or pushed.',
    'delivery': ['webhook'],
    'inputSchema': {
      'type': 'object',
      'properties': {
        'project_id': {
          'type': 'string',
          'enum': projectIds,
          'description': 'The Bridge project to monitor.',
        },
      },
      'required': ['project_id'],
      'additionalProperties': false,
    },
    'payloadSchema': {
      'type': 'object',
      'properties': {
        'event_id': {'type': 'string'},
        'project_id': {'type': 'string'},
        'execution_id': {'type': 'string'},
        'completed_at': {'type': 'string'},
        'final_state': {'type': 'string'},
        'evidence': {
          'type': 'object',
          'properties': {
            'tool': {'type': 'string'},
            'event_id': {'type': 'string'},
          },
          'required': ['tool', 'event_id'],
          'additionalProperties': false,
        },
      },
      'required': [
        'event_id',
        'project_id',
        'execution_id',
        'completed_at',
        'final_state',
        'evidence',
      ],
      'additionalProperties': false,
    },
  },
];

const _stoppingCommon = '''
Each event is derived from state the Bridge has already committed and carries a stable event_id, a state_version, an
occurrence number (a blocker that was resolved and later returns is a NEW occurrence with a new event_id; the same
unchanged blocker is never sent twice) and the facts the owner needs: what finished or stopped, why, what the Bridge or
ChatGPT is doing about it, the exact next action and who must perform it, and whether anything is actually still
running. Report it to the owner in this chat in plain words from the payload. Do not decide or approve anything for the
owner, do not launch work because of it, and treat a repeated event_id as already handled. The Bridge cannot confirm that
a chat message was displayed or pushed; it only knows this webhook was accepted.''';

List<Map<String, Object?>> stoppingPointDefinitions(List<String> projectIds) {
  Map<String, Object?> def(String name, String description) => {
    'name': name,
    'description': '$description$_stoppingCommon',
    'delivery': ['webhook'],
    'inputSchema': {
      'type': 'object',
      'properties': {
        'project_id': {
          'type': 'string',
          'enum': projectIds,
          'description': 'The Bridge project to monitor.',
        },
      },
      'required': ['project_id'],
      'additionalProperties': false,
    },
    'payloadSchema': {
      'type': 'object',
      'properties': {
        'event_id': {'type': 'string'},
        'project_id': {'type': 'string'},
        'kind': {'type': 'string'},
        'occurrence': {'type': 'integer'},
        'state_version': {'type': 'string'},
        'committed_at': {'type': 'string'},
        'label': {'type': 'string'},
        'execution_id': {
          'type': ['string', 'null'],
        },
        'what': {'type': 'string'},
        'why': {'type': 'string'},
        'handling': {'type': 'string'},
        'next_action': {
          'type': 'object',
          'properties': {
            'who': {'type': 'string'},
            'action': {'type': 'string'},
            'control': {'type': 'object'},
          },
          'required': ['who', 'action'],
        },
        'running': {
          'type': 'object',
          'properties': {
            'running': {'type': 'boolean'},
            'execution_id': {
              'type': ['string', 'null'],
            },
          },
          'required': ['running'],
        },
        'decision': {'type': 'object'},
        'blockers': {'type': 'array'},
        'instructions': {'type': 'string'},
      },
      'required': [
        'event_id',
        'project_id',
        'kind',
        'occurrence',
        'state_version',
        'committed_at',
        'label',
        'what',
        'why',
        'handling',
        'next_action',
        'running',
      ],
    },
  };
  return [
    def(
      ownerDecisionRequired,
      'The owner must decide or approve something before the Bridge can continue the work it concerns: an owner decision (with its question, options, recommendation and consequences) or an exact assignment proposal that needs approval. Independent work continues; only what depends on the decision waits.',
    ),
    def(
      workBlocked,
      'Work cannot continue because a prerequisite is missing: access, configuration, or a technical blocker, or because durable state is damaged. It is a blocker, not a question: nothing is waiting for an approval unless a decision event says so.',
    ),
    def(
      workFailed,
      'A Claude Code execution failed, was interrupted or timed out and the Bridge cannot continue automatically (a recoverable failure that routine authorized correction can fix produces no event; execution.completed already reports it for review).',
    ),
    def(
      automationStopped,
      'The owner paused or stopped automation for the project. Nothing new starts; a running task finishes and is reviewed. Only the owner resumes it.',
    ),
    def(
      workEnded,
      'A bounded task, goal or experiment ended and no further step is justified without the owner: goal completed, experiment closed, batch complete.',
    ),
  ];
}

const _transitionCommon = '''
Each event is published after the state transition it reports was durably committed, carries a stable event_id and a
per-project sequence number, and is sent once: a replay, a retry or a server restart never produces a second event for
the same occurrence, and history from before the feature was enabled is never replayed. Report it to the owner in this
chat in plain words from the payload, verify fresh read-only project state, and treat a repeated event_id as already
handled. Do not start a code review, request or record an owner decision, or create a successor because of this event.
The payload separates what the Bridge did (committed the change and published the webhook) from what it cannot observe:
a 2xx webhook answer proves only that the callback accepted the request, not that ChatGPT ran the automation or posted,
displayed or pushed a message.''';

List<Map<String, Object?>> transitionDefinitions(List<String> projectIds) {
  Map<String, Object?> def(
    String name,
    String description,
    Map<String, Object?> extra,
    List<String> required,
  ) => {
    'name': name,
    'description': '$description$_transitionCommon',
    'delivery': ['webhook'],
    'inputSchema': {
      'type': 'object',
      'properties': {
        'project_id': {
          'type': 'string',
          'enum': projectIds,
          'description': 'The Bridge project to monitor.',
        },
      },
      'required': ['project_id'],
      'additionalProperties': false,
    },
    'payloadSchema': {
      'type': 'object',
      'properties': {
        'event_id': {'type': 'string'},
        'project_id': {'type': 'string'},
        'kind': {'type': 'string'},
        'occurrence': {'type': 'integer'},
        'sequence': {'type': 'integer'},
        'state_version': {'type': 'string'},
        'committed_at': {'type': 'string'},
        'occurred_at': {'type': 'string'},
        'execution_id': {
          'type': ['string', 'null'],
        },
        'label': {'type': 'string'},
        'what': {'type': 'string'},
        'next_action': {'type': 'object'},
        'running': {'type': 'object'},
        'delivery': {'type': 'object'},
        'instructions': {'type': 'string'},
        ...extra,
      },
      'required': [
        'event_id',
        'project_id',
        'kind',
        'occurrence',
        'sequence',
        'committed_at',
        'occurred_at',
        'what',
        'delivery',
        ...required,
      ],
    },
  };
  return [
    def(
      ownerDecisionRecorded,
      'An owner decision or exact assignment-proposal approval/rejection was durably recorded (approve, reject, choose or defer; from the Monitor, submit_owner_decision or the CLI). The payload names the decision or proposal id and version, the choice, the authenticated actor and source, the resulting state, related execution ids, and whether work is merely authorized, queued or started. An approval is never proof that work started: that is work.started.',
      {
        'decision': {'type': 'object'},
        'proposal': {'type': 'object'},
        'choice': {'type': 'object'},
        'recorded_by': {'type': 'object'},
        'recorded_at': {'type': 'string'},
        'resulting_state': {'type': 'string'},
        'work': {'type': 'object'},
      },
      ['choice', 'recorded_by', 'resulting_state', 'work'],
    ),
    def(
      workStarted,
      'A particular Claude Code execution actually started (its process was launched), whether it followed an owner-approved proposal or an authorized autonomous successor. A queued, held or merely planned assignment never produces this event.',
      {
        'objective': {
          'type': ['string', 'null'],
        },
        'started_at': {'type': 'string'},
        'proposal_id': {
          'type': ['string', 'null'],
        },
        'predecessor_execution_id': {
          'type': ['string', 'null'],
        },
        'authority': {'type': 'object'},
      },
      ['execution_id', 'started_at', 'authority', 'running'],
    ),
  ];
}

/// Canonical JSON (sorted keys) so key order never makes a new identity.
String canonicalJson(Object? v) {
  if (v is Map) {
    final keys = v.keys.map((k) => '$k').toList()..sort();
    return '{${keys.map((k) => '${jsonEncode(k)}:${canonicalJson(v[k])}').join(',')}}';
  }
  if (v is List) return '[${v.map(canonicalJson).join(',')}]';
  return jsonEncode(v);
}

/// MCP Events subscriptions, owned by the authenticated principal and kept
/// in `state/mcp_events/subscriptions.json` (private file: it holds the
/// signing secrets, which are never logged or shown). A subscription only
/// receives application events after its callback answered a signed,
/// single-use challenge.
class McpEventSubscriptions {
  McpEventSubscriptions(
    this.stateDir, {
    required this.projectIds,
    WebhookSend? send,
    DateTime Function()? clock,
  }) : send = send ?? sendWebhook,
       _clock = clock ?? (() => DateTime.now().toUtc());

  final String stateDir;
  final List<String> Function() projectIds;
  final WebhookSend send;
  final DateTime Function() _clock;

  /// Called (not awaited) with the project id after every successful
  /// subscribe (new, renewed or refreshed).
  void Function(String projectId)? onActivated;

  /// True when the owner paused [id] in the Monitor. Kept outside the
  /// subscription record so a ChatGPT refresh never silently resumes it.
  bool Function(String id)? isPaused;

  String get _path => '$stateDir/mcp_events/subscriptions.json';

  List<Map<String, Object?>> all() {
    final r = readStateJson(_path);
    if (r.missing || r.fault != null) return [];
    final list = r.map!['subscriptions'];
    if (list is! List) return [];
    return list.whereType<Map>().map((m) => m.cast<String, Object?>()).toList();
  }

  /// Why the subscriptions file cannot be trusted (null when missing or readable). Reads show no subscriptions, but a
  /// write is refused: saving a list built from "none" over a damaged file would silently delete every subscription.
  StateFault? get fault => readStateJson(_path).fault;

  void _save(List<Map<String, Object?>> subs) {
    guardWrite(_path);
    writePrivateFile(_path, jsonEncode({'subscriptions': subs}));
  }

  static String subscriptionId(
    String principal,
    String url,
    String name,
    Object? arguments,
  ) =>
      'sub_${sha256Hex(canonicalJson([principal, url, name, arguments ?? const {}])).substring(0, 24)}';

  ({String name, Map<String, Object?> args, Uri url}) _validate(
    Map<String, Object?> params,
  ) {
    final name = params['name'];
    if (!allEventNames.contains(name)) {
      throw McpProtocolError(-32602, 'Unknown event: $name');
    }
    final args = params['arguments'];
    if (args is! Map ||
        args.keys.any((k) => k != 'project_id') ||
        args['project_id'] is! String) {
      throw McpProtocolError(
        -32602,
        'arguments must be {"project_id": "<project>"}',
      );
    }
    if (!projectIds().contains(args['project_id'])) {
      throw McpProtocolError(
        -32602,
        'Not an approved project: ${args['project_id']}',
      );
    }
    final delivery = params['delivery'];
    if (delivery is! Map || delivery['mode'] != 'webhook') {
      throw McpProtocolError(-32602, 'delivery.mode must be "webhook"');
    }
    final url = Uri.tryParse('${delivery['url']}');
    final problem = url == null ? 'invalid url' : callbackUrlProblem(url);
    if (problem != null) {
      throw McpProtocolError(-32602, 'Invalid callback: $problem');
    }
    return (
      name: name as String,
      args: args.cast<String, Object?>(),
      url: url!,
    );
  }

  /// `events/subscribe`: create or refresh, idempotent by identity.
  Future<Map<String, Object?>> subscribe(
    String principal,
    Map<String, Object?> params,
  ) async {
    final v = _validate(params);
    final secret = '${(params['delivery'] as Map)['secret']}';
    if (webhookKey(secret) == null) {
      throw McpProtocolError(
        -32602,
        'delivery.secret must be whsec_ plus base64 of 24-64 bytes',
      );
    }
    final id = subscriptionId(principal, '${v.url}', v.name, v.args);
    final now = _clock();
    final subs = all();
    final old = subs.where((s) => s['id'] == id).firstOrNull;
    final requested = params.containsKey('ttlMs') ? params['ttlMs'] : 0;
    final DateTime? expires = requested == null
        ? null
        : now.add(switch (requested) {
            final int ms when ms > 0 =>
              Duration(milliseconds: ms) < minimumSubscriptionTtl
                  ? minimumSubscriptionTtl
                  : Duration(milliseconds: ms),
            _ => defaultSubscriptionTtl,
          });
    // A verified callback (same principal and URL, same secret) is not
    // challenged again within the cache period.
    final cached = subs.any(
      (s) =>
          s['principal'] == principal &&
          s['url'] == '${v.url}' &&
          s['secret'] == secret &&
          // A callback that answered 410 or was unsubscribed is challenged
          // again: its earlier verification no longer vouches for it.
          s['state'] != 'gone' &&
          s['state'] != 'unsubscribed' &&
          s['verified_at'] != null &&
          now.difference(DateTime.parse('${s['verified_at']}')) <
              verificationCacheFor,
    );
    String? verifiedAt = cached
        ? subs
              .where(
                (s) =>
                    s['url'] == '${v.url}' &&
                    s['secret'] == secret &&
                    s['state'] != 'gone' &&
                    s['state'] != 'unsubscribed',
              )
              .map((s) => s['verified_at'] as String?)
              .whereType<String>()
              .first
        : null;
    if (verifiedAt == null) {
      final reason = await _challenge(id, '${v.url}', secret);
      if (reason != null) {
        log('MCP events: callback verification failed for $id ($reason).');
        throw McpProtocolError(
          callbackEndpointError,
          'Callback verification failed',
          {'reason': reason},
        );
      }
      verifiedAt = now.toIso8601String();
    }
    final previous = old?['secret'] as String?;
    final sub = <String, Object?>{
      'id': id,
      'principal': principal,
      'name': v.name,
      'arguments': v.args,
      'url': '${v.url}',
      'secret': secret,
      // During rotation both keys sign for a short window.
      if (previous != null && previous != secret) ...{
        'previous_secret': previous,
        'rotated_at': now.toIso8601String(),
      },
      'state': 'active',
      'created_at': old?['created_at'] ?? now.toIso8601String(),
      'refreshed_at': now.toIso8601String(),
      'expires_at': expires?.toIso8601String(),
      'verified_at': verifiedAt,
    };
    StateLock.run('$_path.lock', () {
      final current = all();
      final latest = current.where((s) => s['id'] == id).firstOrNull;
      if (canonicalJson(latest) != canonicalJson(old)) {
        throw McpProtocolError(
          -32602,
          'Subscription changed during callback verification; retry the request.',
        );
      }
      _save([
        for (final s in current)
          if (s['id'] != id) s,
        sub,
      ]);
    });
    log(
      'MCP events: subscription $id ${old == null ? 'created' : 'refreshed'} '
      'for ${v.args['project_id']} (host ${v.url.host}).',
    );
    // Expiry is derived, not persisted, so a renewal after a lapse cannot
    // be told from a routine refresh: every successful subscribe offers
    // (the reconciliation is idempotent and sends nothing twice).
    final hook = onActivated;
    if (hook != null) hook('${v.args['project_id']}');
    return {
      'id': id,
      'refreshBefore': expires?.toIso8601String(),
      'cursor': null,
      'truncated': false,
    };
  }

  /// `events/unsubscribe`: idempotent; only the principal's own.
  Map<String, Object?> unsubscribe(
    String principal,
    Map<String, Object?> params,
  ) {
    final v = _validate(params);
    final id = subscriptionId(principal, '${v.url}', v.name, v.args);
    StateLock.run('$_path.lock', () {
      final subs = all();
      final old = subs.where((s) => s['id'] == id).firstOrNull;
      _save([
        for (final s in subs)
          if (s['id'] != id) s,
        {
          ...?old, 'id': id, 'principal': principal, 'name': v.name,
          'arguments': v.args, 'url': '${v.url}', 'state': 'unsubscribed',
          // Exactly the one subscription this request named (principal, address, event, project): never another
          // conversation's, even for the same project and event.
          'ended_at': _clock().toIso8601String(),
          'ended_via': 'events/unsubscribe',
        },
      ]);
    });
    log('MCP events: subscription $id unsubscribed.');
    return {};
  }

  /// Active, verified, unexpired subscriptions for [projectId].
  List<Map<String, Object?>> activeFor(
    String projectId, {
    String name = executionCompleted,
  }) {
    final now = _clock();
    return [
      for (final s in all())
        if (s['state'] == 'active' &&
            (s['name'] ?? executionCompleted) == name &&
            !(isPaused?.call('${s['id']}') ?? false) &&
            s['verified_at'] != null &&
            (s['arguments'] as Map?)?['project_id'] == projectId &&
            (s['expires_at'] == null ||
                DateTime.parse('${s['expires_at']}').isAfter(now)))
          s,
    ];
  }

  /// Owner-supplied callback URL check (the same rules as a subscribe).
  static String? callbackProblemOf(String url) {
    final u = Uri.tryParse(url);
    if (u == null) return 'invalid url';
    // A ChatGPT conversation page is a chat to read, not a receiver of signed webhooks: it is refused before any
    // challenge is sent, so no request ever goes to a chat page.
    final host = u.host.toLowerCase();
    if (host == 'chatgpt.com' ||
        host.endsWith('.chatgpt.com') ||
        host == 'chat.openai.com') {
      return 'this is a ChatGPT page address, not a webhook receiver; a chat address can only be recorded as a description of where you believe events arrive';
    }
    return callbackUrlProblem(u);
  }

  /// Sends the signed, single-use challenge to [url] (see [_challenge]).
  Future<String?> verifyCallback(String id, String url, String secret) =>
      _challenge(id, url, secret);

  DateTime get now => _clock();

  /// Adds or replaces one record under the file lock. [expect]: the record
  /// must still equal it (null: must not exist), else a [StateError].
  void put(
    Map<String, Object?> sub, {
    Map<String, Object?>? expect,
    bool check = false,
  }) => StateLock.run('$_path.lock', () {
    final current = all();
    final latest = current.where((s) => s['id'] == sub['id']).firstOrNull;
    if (check && canonicalJson(latest) != canonicalJson(expect)) {
      throw StateError('The subscription changed; reload it.');
    }
    _save([
      for (final s in current)
        if (s['id'] != sub['id']) s,
      sub,
    ]);
  });

  /// Deletes the record. Pending deliveries to it become `not_sent`.
  bool remove(String id) => StateLock.run('$_path.lock', () {
    final current = all();
    if (!current.any((s) => s['id'] == id)) return false;
    _save([
      for (final s in current)
        if (s['id'] != id) s,
    ]);
    return true;
  });

  Map<String, Object?>? byId(String id) =>
      all().where((s) => s['id'] == id).firstOrNull;

  /// The receiver said the subscription is gone (410): stop delivering.
  void markGone(String id) => StateLock.run(
    '$_path.lock',
    () => _save([
      for (final s in all())
        s['id'] == id
            ? {...s, 'state': 'gone', 'ended_at': _clock().toIso8601String()}
            : s,
    ]),
  );

  /// For the dashboard: no URLs beyond the host, never secrets.
  List<Map<String, Object?>> summary() {
    final now = _clock();
    return [
      // Bridge-managed webhooks are not ChatGPT Work subscriptions.
      for (final s in all())
        if (s['managed_by'] != 'bridge')
          {
            'id': s['id'],
            'project_id': (s['arguments'] as Map?)?['project_id'],
            'host': Uri.tryParse('${s['url']}')?.host,
            'state':
                s['state'] == 'active' &&
                    s['expires_at'] != null &&
                    !DateTime.parse('${s['expires_at']}').isAfter(now)
                ? 'expired'
                : s['state'] == 'active' &&
                      (isPaused?.call('${s['id']}') ?? false)
                ? 'paused'
                : s['state'],
            'verified_at': s['verified_at'],
            'created_at': s['created_at'],
            'refreshed_at': s['refreshed_at'],
            'expires_at': s['expires_at'],
          },
    ];
  }

  /// Signing keys: the current one and, for a day after a rotation, the
  /// previous one.
  List<List<int>> keysOf(Map<String, Object?> sub) {
    final keys = [webhookKey('${sub['secret']}')!];
    final prev = sub['previous_secret'] as String?;
    final at = DateTime.tryParse('${sub['rotated_at']}');
    if (prev != null &&
        at != null &&
        _clock().difference(at) < const Duration(days: 1)) {
      keys.add(webhookKey(prev)!);
    }
    return keys;
  }

  /// Sends the signed, single-use challenge; null when the callback echoed
  /// it, else a categorized reason.
  Future<String?> _challenge(String id, String url, String secret) async {
    final challenge = randomToken(24);
    final body = utf8.encode(
      jsonEncode({'type': 'verification', 'challenge': challenge}),
    );
    final msgId = 'msg_verification_${randomToken(9)}';
    final ts = _clock().millisecondsSinceEpoch ~/ 1000;
    final r = await send(Uri.parse(url), {
      'Content-Type': 'application/json',
      'webhook-id': msgId,
      'webhook-timestamp': '$ts',
      'webhook-signature': webhookSignature(
        [webhookKey(secret)!],
        msgId,
        ts,
        body,
      ),
      'X-MCP-Subscription-Id': id,
    }, body);
    if (r.error != null) {
      return r.error!.startsWith('network') || r.error!.startsWith('dns')
          ? 'unreachable'
          : r.error!.contains('redirect')
          ? 'redirect'
          : 'blocked_destination';
    }
    final status = r.status ?? 0;
    if (status < 200 || status >= 300) return 'http_$status';
    try {
      final echoed = (jsonDecode(r.body) as Map)['challenge'];
      return echoed is String && constantTimeEquals(echoed, challenge)
          ? null
          : 'challenge_failed';
    } catch (_) {
      return 'challenge_failed';
    }
  }
}
