import '../review/lineage.dart';
import '../review/decisions.dart' show unresolvedDecisionStates;
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../review/completion_events.dart'
    show continuationEventIdFor, eventIdFor;
import '../review/review_claims.dart';
import 'monitor_state.dart';

/// One stage of a finished execution's way to review: what happened, when,
/// and whether the destination itself confirmed it.
typedef DeliveryStage = Map<String, Object?>;

/// [deliveryStatus] for [e] from the monitor's stores; null while active.
Map<String, Object?>? deliveryFor(MonitorService s, Execution e) {
  if (isActive(e.state)) return null;
  final config = s.manager.config;
  final state = config.stateDir;
  Map? json(String path) {
    final f = File(path);
    if (!f.existsSync()) return null;
    try {
      return jsonDecode(f.readAsStringSync()) as Map;
    } catch (_) {
      return null;
    }
  }

  final successor = s.manager
      .recent(e.projectId, limit: 50)
      .where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))
      .firstOrNull;
  final latest = s.manager
      .recent(e.projectId, limit: 20)
      .where((x) => !isActive(x.state))
      .firstOrNull;
  final control = s.automation?.read(e.projectId);
  final planned = (control?['planned'] as Map?)?.cast<String, Object?>();
  // The shared continuation decision for the latest execution: the same
  // answer get_pending_handoff gives and run_claude_task enforces.
  final cont = latest?.id == e.id
      ? s.automation?.continuation.evaluate(e.projectId)
      : null;
  final post = latest?.id == e.id
      ? s.automation?.postReviewStatus(e.projectId)
      : null;
  return deliveryStatus(
    finishedAt: e.finishedAt?.toIso8601String(),
    evidenceAt: s.manager.readEvidence(e)?['computed_at'] as String?,
    event: s.events?.read(eventIdFor(e.id)),
    handoff: json('$state/chatgpt_handoff/handoffs/${eventIdFor(e.id)}.json'),
    claim: ReviewClaims(state).read(e.id),
    record: s.completions?.read(e),
    successorId: successor?.id,
    successorAt: successor?.createdAt.toIso8601String(),
    successorState: successor?.lifecycle,
    nextBlocker: post?['state'] == 'waiting_for_owner' || post?['state'] == 'blocked'
        ? post!['reason'] as String?
        : cont?.blockedBecause,
    // The wait keeps its own cause (recovery, protected operation, missing evidence); only a wait with no recorded
    // cause is the generic owner judgment.
    nextBlockedBy: post?['state'] == 'waiting_for_owner' || post?['state'] == 'blocked'
        ? (post!['blocked_by'] as String? ?? (cont?.block ?? cont?.plannedBlock)?.code ?? 'owner_judgment')
        : (cont?.block ?? cont?.plannedBlock)?.code,
    recovery: cont?.recovery,
    // The decision the review raised (its lifecycle, not the review flag).
    decision: s.automation?.autonomy?.decisions?.forExecution(e).lastOrNull,
    destination: config.chatgptHandoff?['conversation_url'] as String?,
    cloud: config.chatgptHandoff == null
        ? null
        : cloudFallbackFor(state, config.chatgptHandoff),
    mcp: s.mcpOutbox?.read(eventIdFor(e.id)),
    continuation: s.mcpOutbox?.read(continuationEventIdFor(e.id)),
    subscriptions: [
      for (final x in s.mcpSubscriptions?.summary() ?? const [])
        if (x['project_id'] == e.projectId) x,
    ],
    // A proposal made after this execution finished is its next assignment.
    planned:
        planned != null &&
            e.finishedAt != null &&
            (DateTime.tryParse('${planned['at']}')?.isAfter(e.finishedAt!) ??
                false)
        ? planned
        : null,
    authorized: cont?.authorized ?? false,
  );
}

/// The MCP Events stages: is ChatGPT Work subscribed, and did the
/// execution.completed webhook reach it (receipt only, never a review).
List<DeliveryStage> _mcpStages(
  Map? mcp,
  List<Map<String, Object?>> subscriptions, [
  Map? continuation,
]) {
  final active = subscriptions.where((x) => x['state'] == 'active').toList();
  final deliveries = ((mcp?['deliveries'] as Map?) ?? const {}).values
      .cast<Map>()
      .toList();
  final delivered = deliveries.where((d) => d['state'] == 'delivered');
  final pending = deliveries.where((d) => d['state'] == 'pending');
  final failed = deliveries.where((d) => d['state'] == 'failed');
  return [
    {
      'id': 'subscription',
      'label': 'ChatGPT Work subscribed (MCP Events)',
      'state': active.isNotEmpty
          ? 'active'
          : subscriptions.any((x) => x['state'] == 'expired')
          ? 'expired'
          : 'none',
      'at': ?active.map((x) => x['verified_at'] as String?).firstOrNull,
      'detail': active.isNotEmpty
          ? '${active.length} verified subscription(s) to execution.completed'
                '${active.first['expires_at'] == null ? '' : '; renew before ${active.first['expires_at']}'}'
          : 'No verified ChatGPT Work subscription for this project',
    },
    {
      'id': 'webhook',
      'label': 'Event delivered to ChatGPT (webhook)',
      'state': delivered.isNotEmpty
          ? 'done'
          : pending.isNotEmpty
          ? 'pending'
          : failed.isNotEmpty
          ? 'failed'
          : 'none',
      'at': ?delivered.map((d) => d['delivered_at'] as String?).firstOrNull,
      'detail': delivered.isNotEmpty
          ? 'HTTP ${delivered.first['last_status']}: ChatGPT received the '
                'event (receipt only: not a review or a phone notification)'
          : pending.isNotEmpty
          ? 'Attempt ${pending.first['attempts']} pending; next at '
                '${pending.first['next_attempt_at'] ?? 'now'}'
          : failed.isNotEmpty
          ? 'Failed after ${failed.first['attempts']} attempt(s): '
                '${failed.first['last_error'] ?? 'HTTP ${failed.first['last_status']}'}'
          : mcp == null
          ? 'Not sent: no subscription when it completed'
          : deliveries
                    .map((d) => d['reason'])
                    .whereType<String>()
                    .firstOrNull ??
                'Not sent',
    },
    // Sent after the review is recorded, so the subscription's task
    // continues the cycle (a receipt, like the first; not a launch).
    if (continuation != null)
      {
        'id': 'continuation_event',
        'label': 'Continuation event delivered to ChatGPT (webhook)',
        'state': switch ([
          for (final d
              in ((continuation['deliveries'] as Map?) ?? const {}).values)
            (d as Map)['state'],
        ]) {
          final st when st.contains('delivered') => 'done',
          final st when st.contains('pending') => 'pending',
          final st when st.contains('failed') => 'failed',
          _ => 'none',
        },
        'at': ?[
          for (final d
              in ((continuation['deliveries'] as Map?) ?? const {}).values)
            (d as Map)['delivered_at'] as String?,
        ].nonNulls.firstOrNull,
        'detail':
            '${continuation['event_id']}: wakes the event task to launch '
            'the authorized successor or report why it cannot',
      },
  ];
}

/// Where a finished execution stands between "Claude Code exited" and "the
/// next cycle started", from the records the bridge already keeps (the
/// execution, its evidence, the completion event, the Chrome handoff, the
/// review claim, the completion record and any successor). Each stage is
/// its own fact: publishing to GitHub is not a notification, a fetch by a
/// ChatGPT task is not a review, and "delivered" needs the destination's
/// own confirmation.
Map<String, Object?> deliveryStatus({
  required String? finishedAt,
  required String? evidenceAt,
  required Map? event,
  required Map? handoff,
  required Map? claim,
  required Map? record,
  required String? successorId,
  required String? successorAt,
  required String? nextBlocker,
  required Map? cloud,
  String? nextBlockedBy,
  Map? recovery,
  Map? decision,
  String? destination,
  Map? mcp,
  Map? continuation,
  List<Map<String, Object?>> subscriptions = const [],
  Map? planned,
  bool authorized = false,
  String? successorState,
}) {
  final review = (record?['review'] as Map?) ?? const {};
  final reviewed =
      review['status'] != null && review['status'] != 'not_reviewed';
  final published = event?['published'] as Map?;
  final github = '${event?['channel'] ?? ''}'.startsWith('github');
  final hState = handoff?['state'];
  final confirmed =
      handoff?['submitted'] == true && handoff?['message_confirmed'] == true;
  final mac = record?['notification'] as Map?;
  final history = ((claim?['history'] as List?) ?? const []).whereType<Map>();
  final reviewer = history
      .where((h) => '${h['event']}'.startsWith('review recorded'))
      .map((h) => h['holder'])
      .lastOrNull;
  // The grant the review was made under (or the current one): holder and
  // the route its caller declared (recorded since 2026-10-27).
  final grant = history
      .where((h) => h['event'] == 'claimed' || h['event'] == 'taken over')
      .lastOrNull;
  final route = grant?['route'] as String?;
  final notification = notificationOutcome(
    reviewed: reviewed,
    reviewer: reviewer as String?,
    route: route,
    handoff: handoff,
    decision: decision,
    successorId: successorId,
    destination: destination,
    ownerReport: record?['owner_report'] as Map?,
  );

  DeliveryStage stage(
    String id,
    String label,
    String state, {
    String? at,
    String? detail,
  }) => {
    'id': id,
    'label': label,
    'state': state,
    'at': ?at,
    'detail': ?detail,
  };

  final reportFailures =
      ((record?['owner_report_failures'] as List?) ?? const [])
          .whereType<Map>()
          .toList();
  final stages = <DeliveryStage>[
    stage('completed', 'Execution completed', 'done', at: finishedAt),
    stage(
      'evidence',
      'Evidence finalized',
      evidenceAt == null ? 'missing' : 'done',
      at: evidenceAt,
    ),
    if (event == null)
      stage('published', 'Completion event published', 'none')
    else
      stage(
        'published',
        github
            ? 'Completion event published to GitHub'
            : 'Completion event recorded (local)',
        published == null
            ? (event['state'] == 'failed' ? 'failed' : 'pending')
            : 'done',
        at: published?['at'] as String?,
        detail: github
            ? '${published?['url'] ?? event['last_error'] ?? ''} — a trigger '
                  'for a ChatGPT task, not a notification to you'
            : null,
      ),
    ..._mcpStages(mcp, subscriptions, continuation),
    stage(
      'fetched',
      'Fetched by a ChatGPT task',
      event?['acknowledged_at'] == null ? 'none' : 'done',
      at: event?['acknowledged_at'] as String?,
      detail: event?['acknowledged_at'] == null
          ? null
          : reviewed && (reviewer == 'event_task' || reviewer == 'github_event')
          ? 'that task recorded the review'
          : 'a fetch is not a review${reviewed ? '' : ': no review followed it'}',
    ),
    stage(
      'claimed',
      'Review claimed',
      grant == null ? 'none' : 'done',
      at: grant?['at'] as String?,
      detail: grant == null
          ? null
          : '${_holderName(grant['holder'])}'
                '${route == null ? '' : ' (route: ${_routeName(route)})'}, '
                'generation ${grant['generation']}',
    ),
    stage(
      'delivered',
      'Delivered to your ChatGPT conversation',
      handoff == null
          ? 'none'
          : confirmed
          ? 'done'
          : switch (hState) {
              'uncertain' => 'uncertain',
              'failed' => 'failed',
              'held' || 'reviewed' || 'continued' => 'not_needed',
              _ => 'waiting',
            },
      at: confirmed ? handoff!['submitted_at'] as String? : null,
      detail: handoff == null
          ? 'No local handoff is configured'
          : confirmed
          ? 'The message was submitted and seen in the conversation'
          : hState == 'waiting' || hState == 'pending'
          ? '${handoff['error'] ?? 'Waiting to send'}'
          : hState == 'uncertain'
          ? 'It may have been sent; never resent automatically'
          : null,
    ),
    stage(
      'owner',
      'Local macOS notification request',
      mac?['state'] == 'sent' ? 'mac_only' : 'none',
      at: mac?['at'] as String?,
      detail: mac?['state'] == 'sent'
          ? 'A macOS notification request was sent (${mac?['channel']}); '
                'it does not reach your phone and its receipt is not confirmed'
          : 'No notification to you was recorded',
    ),
    stage(
      'review',
      'ChatGPT review',
      !reviewed
          ? 'pending'
          : review['status'] == 'needs_correction'
          ? 'correction'
          : review['acceptance_met'] == false
          ? 'not_met'
          : 'accepted',
      at: review['at'] as String?,
      detail: reviewed
          ? 'Recorded by ${_holderName(reviewer) ?? review['by'] ?? 'ChatGPT'}'
          : (claim?['state'] == 'claimed'
                ? 'Claimed by ${_holderName(claim?['holder'])} since ${claim?['claimed_at']}'
                : null),
    ),
    stage(
      'work_report',
      'ChatGPT report statement recorded',
      record?['owner_report'] != null
          ? 'done'
          : reportFailures.isNotEmpty
          ? 'failed'
          : 'none',
      at:
          (record?['owner_report'] as Map?)?['recorded_at'] as String? ??
          (record?['owner_report'] as Map?)?['at'] as String? ??
          (reportFailures.isNotEmpty
              ? reportFailures.last['at'] as String?
              : null),
      detail: record?['owner_report'] != null
          ? 'ChatGPT’s statement that it posted a report; owner receipt and platform push are not confirmed.${reportFailures.isEmpty ? '' : ' ${reportFailures.length} earlier attempt(s) failed before it.'}'
          : reportFailures.isNotEmpty
          ? 'ChatGPT recorded that it could not post the report (${reportFailures.last['reason']}). The report is still pending and can be posted later; nothing was rerun or approved.'
          : null,
    ),
    stage(
      'proposed',
      'Next assignment proposed',
      planned == null ? 'none' : 'done',
      at: planned?['at'] as String?,
      detail: planned == null
          ? null
          : '${planned['status']}: ${planned['chars']} characters',
    ),
    stage(
      'next',
      'Next cycle',
      successorId != null
          ? 'launched' // the stable contract the Monitor and subscriptions read; queue versus process start is in the detail
          : nextBlocker != null
          ? switch (nextBlockedBy) {
              'owner_recovery' => 'owner_recovery_required',
              'owner_judgment' => 'owner_judgment',
              'protected_operation' => 'blocked_protected',
              _ => 'blocked',
            }
          : reviewed && authorized
          ? (planned == null ? 'authorized' : 'ready')
          : 'none',
      at: successorId != null ? successorAt : null,
      detail:
          (successorId == null ? null : '$successorId${successorState == null ? '' : ' ($successorState)'}') ??
          nextBlocker ??
          (reviewed && authorized
              ? '${recovery == null ? '' : 'The owner authorized recovery after the cancellation (${recovery['authorized_at']}). '}'
                    '${_notLaunched(review)}'
              : null),
    ),
    if (decision != null)
      stage(
        'decision',
        'Owner approval',
        unresolvedDecision(decision) ? 'owner_approval_required' : 'done',
        at: decision['raised_at'] as String?,
        detail:
            '${decision['id']} (${decision['kind']}, ${decision['state']})'
            '${unresolvedDecision(decision) ? ': resolve with resolve_user_decision in your words' : ''}',
      ),
    stage(
      'report',
      'Completion report to you',
      notification['state'] as String,
      at: notification['delivered_at'] as String?,
      detail: notification['detail'] as String?,
    ),
    // The report's local copy, or a composer blocker (the review request's
    // own wait is the "delivered" stage).
    if (notification['local_blocker'] case final Map b
        when (notification['states'] as Map)['local_report_pending'] == true ||
            b['kind'] == 'owner_draft' ||
            b['kind'] == 'bridge_text')
      stage(
        'local_copy',
        'Local copy to your project conversation',
        b['kind'] == 'bridge_text' ? 'waiting' : 'blocked',
        detail: '${b['detail']}',
      ),
  ];
  return {
    'stages': stages,
    'notification': notification,
    'platform_push_delivery': 'unknown',
    'blocker': _blocker(
      reviewed: reviewed,
      successorId: successorId,
      nextBlocker:
          nextBlocker ?? (reviewed && authorized ? _notLaunched(review) : null),
      handoff: handoff,
      confirmed: confirmed,
      event: event,
      cloud: cloud,
    ),
    'note':
        'Published, fetched, delivered and reviewed are separate facts. Only '
        'a confirmed message or recorded review establishes completion receipt, '
        'not owner notification. A recorded owner report is ChatGPT’s statement '
        'that it posted one; platform push delivery is unknown. Only '
        'execution.completed (ready for review), the stopping-point events (owner.decision_required, work.blocked, work.failed, automation.stopped, work.ended) and the transition events (owner.decision_recorded, work.started) are supported; there is no stream of ordinary status changes or progress. A webhook 2xx for any of them proves only that the callback accepted the request.',
    'capability_limits': publicationLimits,
  };
}

/// What the supported integration can and cannot do, stated once so no stage
/// is reported as successful on evidence the Bridge cannot have.
const publicationLimits = <String>[
  'Event publication only means the Bridge sent (or queued) a signed webhook and the receiver answered 2xx; it does not prove ChatGPT started a run.',
  'Fetching completion evidence proves a tool call, not that the review finished.',
  'record_owner_report records ChatGPT\'s statement that it posted a report. The Bridge has no API to read the conversation, so it cannot see a message, a message id or a read receipt.',
  'A ChatGPT message does not prove a device push notification was delivered; the Bridge has no push-delivery signal.',
  'An MCP Events run happens in a Work chat the platform creates. The Bridge cannot post an immediate acknowledgement into, or initiate a message in, the owner\'s existing project conversation; its only supported route there is the local handoff typed into the Bridge-owned Chrome window, whose delivery it can confirm only by seeing the submitted message.',
  'The saved response instructions of the ChatGPT subscription cannot be read or edited by the Bridge; the owner updates them in the existing Work task.',
];

/// The exact reason the chain stopped, or null when it reached the end.
String? _blocker({
  required bool reviewed,
  required String? successorId,
  required String? nextBlocker,
  required Map? handoff,
  required bool confirmed,
  required Map? event,
  required Map? cloud,
}) {
  if (successorId != null) return null;
  if (reviewed) return nextBlocker;
  final parts = <String>[
    if (handoff != null && !confirmed)
      'local handoff ${handoff['state']}'
          '${handoff['error'] == null ? '' : ': ${handoff['error']}'}',
    if (event?['acknowledged_at'] != null)
      'a ChatGPT path fetched the event at '
          '${event!['acknowledged_at']} but recorded no review',
    if (cloud != null && cloud['status'] != 'available')
      'scheduled-task fallback ${cloud['status']}'
          '${cloud['reason'] == null ? '' : ': ${cloud['reason']}'}',
  ];
  return parts.isEmpty
      ? 'Awaiting ChatGPT review'
      : 'Awaiting ChatGPT review — ${parts.join('; ')}';
}

/// Per project: whether a finished run can still be reviewed while the Mac
/// is locked or its displays are asleep (the local handoff then waits): an
/// active MCP Events subscription, and how many reviews event-triggered
/// ChatGPT tasks have actually recorded for it (end-to-end evidence).
Map<String, Object?> lockedMacCoverage(MonitorService s) {
  final subs = [
    for (final x in s.mcpSubscriptions?.summary() ?? const [])
      if (x['state'] == 'active') x,
  ];
  final reviews = <String, int>{};
  for (final c in ReviewClaims(s.manager.config.stateDir).all()) {
    if ((c['reviewed'] as Map?)?['holder'] != ReviewClaims.eventTask) continue;
    final p = s.manager.get('${c['execution_id']}')?.projectId;
    if (p != null) reviews[p] = (reviews[p] ?? 0) + 1;
  }
  return {
    for (final p in s.manager.config.activeProjects)
      p.id: {
        'subscribed': subs.any((x) => x['project_id'] == p.id),
        'expires_at': subs
            .where((x) => x['project_id'] == p.id)
            .map((x) => x['expires_at'])
            .firstOrNull,
        'event_reviews': reviews[p.id] ?? 0,
      },
  };
}

/// The authorized-but-not-launched reason, with when it became authorized.
String _notLaunched(Map review) =>
    'Authority has permitted a successor since the review (${review['at'] ?? 'time unrecorded'}), '
    'but the successor is not launched: nothing is proposed, queued or running for it, and no ChatGPT path has called run_claude_task with '
    'follows_execution_id yet';

/// A declared handoff source in plain words.
String _routeName(String route) => switch (route) {
  'mcp_event' => 'MCP Events',
  'github_event' => 'GitHub pull request',
  'scheduled_task' => 'scheduled task',
  'conversation' => 'conversation',
  _ => route,
};

/// A claim holder in plain words.
String? _holderName(Object? holder) => switch (holder) {
  'event_task' || 'github_event' => 'the event-triggered ChatGPT task',
  'local_handoff' => 'your conversation (Mac handoff)',
  'conversation' => 'a ChatGPT conversation',
  'scheduled_task' => 'the ChatGPT scheduled task',
  null => null,
  _ => '$holder',
};

/// Whether a stored user decision still waits for the owner.
bool unresolvedDecision(Map d) =>
    unresolvedDecisionStates.contains(d['state']);

/// The notification outcome of a finished execution, kept apart from its
/// review: who reviewed (once) is not where the owner was told. Built from
/// the durable handoff record (the Bridge's one delivery path into the
/// owner's conversation) and the review claim; never from an MCP webhook
/// receipt, which only proves ChatGPT received an event.
///
/// States:
/// - `delivered`: the message was sent and the Bridge saw it in the owner's
///   conversation;
/// - `unconfirmed`: sent without that confirmation, or reported only in
///   another ChatGPT chat the Bridge cannot see;
/// - `pending`: owed and waiting (a draft, a locked Mac, a retry);
/// - `failed`: the latest attempt failed in a way the owner must fix (it
///   is still retried);
/// - `not_needed`: the owner's own conversation did the review itself;
/// - `none`: nothing to report yet (no review recorded).
/// What keeps a local delivery from going out, from its last attempt's
/// readiness checks: `owner_draft` (text in the composer that is not one
/// of the Bridge's own messages; its ownership is unverified and it is
/// never touched), `bridge_text` (the Bridge's own earlier message, which
/// the next attempt resumes or replaces), another failed check, or the
/// session; null when nothing is known.
Map<String, Object?>? localBlocker(Map? handoff) {
  final checks = ((handoff?['checks'] as List?) ?? const []).whereType<Map>();
  final failed = checks.where((c) => c['pass'] != true).toList();
  final composer = failed.where((c) => c['check'] == 'composer_empty');
  if (composer.isNotEmpty) {
    final evidence = '${composer.first['evidence']}';
    return evidence.startsWith('contains a draft')
        ? {
            'kind': 'owner_draft',
            'detail':
                'Text in the Bridge window\'s composer is not one of the '
                'Bridge\'s own messages (ownership not verified); it is never '
                'sent or changed. Send or clear it in the Bridge\'s window.',
            'evidence': evidence,
          }
        : {
            'kind': 'bridge_text',
            'detail':
                'The composer holds the Bridge\'s own earlier message; the '
                'next attempt sends it (if it is this report) or replaces it.',
            'evidence': evidence,
          };
  }
  if (failed.isNotEmpty) {
    return {
      'kind': '${failed.first['check']}',
      'detail': '${failed.first['evidence']}',
    };
  }
  final error = handoff?['error'];
  return error == null ? null : {'kind': 'other', 'detail': '$error'};
}

Map<String, Object?> notificationOutcome({
  required bool reviewed,
  required String? reviewer,
  required String? route,
  required Map? handoff,
  required Map? decision,
  required String? successorId,
  required String? destination,
  Map? ownerReport,
}) {
  // The MCP Events run's own statement that it posted the report in its
  // Work chat (record_owner_report): the primary cloud report, which the
  // Bridge cannot observe.
  final workChat = ownerReport == null
      ? null
      : 'Posted in the MCP Events Work chat at ${ownerReport['recorded_at']} '
            '(the run\'s statement; ChatGPT shows it in that chat and its '
            'Scheduled view; the Bridge cannot observe that you saw it). ';
  final submitted = handoff?['submitted'] == true;
  final confirmed = submitted && handoff?['message_confirmed'] == true;
  final elsewhere =
      reviewer == ReviewClaims.eventTask || reviewer == ReviewClaims.cloud;
  final hState = '${handoff?['state'] ?? ''}';
  final kind = handoff?['notification'] ?? (submitted ? 'review' : null);
  final String state;
  final String detail;
  if (confirmed) {
    state = 'delivered';
    detail = kind == 'report'
        ? 'The report of the review made elsewhere was delivered to your '
              'ChatGPT conversation and seen there'
        : 'Delivered to your ChatGPT conversation and seen there';
  } else if (hState == 'superseded') {
    // History, reconciled against the current project state: nothing to
    // act on, and never sent.
    state = 'superseded';
    detail =
        '${workChat ?? ''}Historical, not sent to your conversation: '
        '${handoff!['reason']}';
  } else if (submitted) {
    state = 'unconfirmed';
    detail =
        'Sent to your ChatGPT conversation, but the Bridge did not see '
        'the message there';
  } else if (!reviewed) {
    // Delivering the review request itself is the "delivered" stage.
    state = 'none';
    detail = 'Nothing to report until a review is recorded';
  } else if (!elsewhere) {
    state = 'not_needed';
    detail = 'Your conversation reviewed it itself';
  } else if (handoff?['needs_attention'] != null) {
    state = 'failed';
    detail =
        '${workChat ?? ''}Report to your project conversation not delivered '
        '(retried): ${handoff!['needs_attention']}';
  } else if (const {'pending', 'waiting', 'delivering'}.contains(hState)) {
    // The cloud run's post is the primary report; the local copy waits.
    state = workChat == null ? 'pending' : 'unconfirmed';
    detail =
        '${workChat ?? ''}The copy for your project conversation is waiting: '
        '${handoff?['error'] ?? hState}';
  } else if (workChat != null) {
    state = 'unconfirmed';
    detail = workChat.trim();
  } else {
    state = 'unconfirmed';
    detail = route == 'mcp_event' || reviewer == ReviewClaims.eventTask
        ? 'Reviewed by the MCP Events automation in its own ChatGPT chat; no '
              'report reached your conversation through the Bridge'
              '${handoff == null ? ' (no local handoff is set up)' : ''}'
        : 'Reviewed by the scheduled task; no report reached your '
              'conversation through the Bridge';
  }
  final approval = decision != null && unresolvedDecision(decision);
  final localPending = const {
    'pending',
    'waiting',
    'delivering',
  }.contains(hState);
  final isReport = kind == 'report' || handoff?['report_of'] != null;
  return {
    'state': state,
    'detail': detail,
    // Each fact on its own: an approval stays actionable (decision id,
    // Work-chat report) whatever happens to the local copy.
    'states': {
      'execution_completed': true,
      'review_completed': reviewed,
      'owner_approval_required': approval,
      'report_generated': isReport || ownerReport != null,
      'report_posted_work_chat': ownerReport != null,
      'local_report_pending': isReport && localPending,
      'local_report_superseded': hState == 'superseded',
      'local_report_delivered': isReport && confirmed,
      'owner_decision_resolved': decision != null && !approval,
    },
    'local_blocker': localPending ? localBlocker(handoff) : null,
    'review_outcome': reviewed ? 'recorded' : 'pending',
    'reviewed_by': reviewer,
    'decision_required': decision != null && unresolvedDecision(decision),
    'decision_id': decision?['id'],
    // The only observable sign the owner received an approval request:
    // they resolved it in their own words.
    'owner_acted': decision != null && !unresolvedDecision(decision),
    'work_chat_report': ownerReport,
    'successor': successorId,
    'destination': destination,
    'mechanism': handoff == null && destination == null
        ? null
        : 'local_handoff (the Bridge\'s own Chrome window)',
    'event_id': handoff?['event_id'],
    'attempt_state': handoff?['state'],
    'attempts': handoff?['attempts'],
    'delivered_at': submitted ? handoff!['submitted_at'] : null,
    'confirmed': confirmed,
    'last_error': confirmed ? null : handoff?['error'],
  };
}

/// What the Bridge can establish about the event-driven path of one
/// project, from observed records only. Every state names its evidence; a
/// subscription is "subscribed" only after its callback answered the signed
/// challenge, a webhook "delivered" only when ChatGPT's endpoint answered
/// 2xx (receipt, never a review), and "acknowledged" only when ChatGPT read
/// the event through get_completion_event.
Map<String, Object?> projectIntegration(MonitorService s, String projectId) {
  final subs = [
    for (final x in s.mcpSubscriptions?.summary() ?? const [])
      if (x['project_id'] == projectId) x,
  ];
  final active = subs.where((x) => x['state'] == 'active').toList();
  final subscription = active.isNotEmpty
      ? 'subscribed'
      : subs.any((x) => x['state'] == 'expired')
      ? 'expired'
      : 'not_configured';
  final finished = s.manager
      .recent(projectId, limit: 30)
      .where((e) => !isActive(e.state))
      .toList();
  Map<String, Object?>? published;
  Execution? publishedFor;
  for (final e in finished) {
    final r = s.mcpOutbox?.read(eventIdFor(e.id));
    if (r != null) {
      published = r;
      publishedFor = e;
      break;
    }
  }
  final deliveries = [
    for (final d in ((published?['deliveries'] as Map?) ?? const {}).values)
      (d as Map).cast<String, Object?>(),
  ];
  final deliveredEntries = [
    for (final en in ((published?['deliveries'] as Map?) ?? const {}).entries)
      if ((en.value as Map)['state'] == 'delivered')
        (id: '${en.key}', d: (en.value as Map).cast<String, Object?>()),
  ];
  final failed = deliveries.where((d) => d['state'] == 'failed');
  final pending = deliveries.where((d) => d['state'] == 'pending');
  final notSent = deliveries.where((d) => d['state'] == 'not_sent');
  // A non-2xx answer carries no transport error, so the HTTP status is
  // the evidence of the failure.
  String? why(Map<String, Object?> d) =>
      d['last_error'] as String? ??
      (d['last_status'] == null ? null : 'HTTP ${d['last_status']}');
  final lastError = [...failed, ...pending].map(why).nonNulls.firstOrNull;
  final failing = [...failed, ...pending].firstOrNull;
  final ack = publishedFor == null
      ? null
      : s.events?.read(eventIdFor(publishedFor.id))?['acknowledged_at'];
  Map? lastReview;
  String? reviewedExec;
  for (final e in finished) {
    final r = s.completions?.read(e)?['review'] as Map?;
    // Only a decision recorded after the evidence was final counts; a
    // run that finished before review tracking ("not_tracked") never does.
    final rec = s.completions?.read(e);
    if (r != null &&
        (r['status'] == 'reviewed' || r['status'] == 'needs_correction') &&
        '${r['at']}'.compareTo('${rec?['recorded_at'] ?? ''}') >= 0) {
      lastReview = r;
      reviewedExec = e.id;
      break;
    }
  }
  final cont = s.automation?.continuation.evaluate(projectId);
  final health = _notificationHealth(
    s,
    projectId,
    finished.firstOrNull,
    subscription,
  );
  return {
    'health': health,
    'subscription': subscription,
    'subscription_expires_at': active.map((x) => x['expires_at']).firstOrNull,
    'last_event': published == null
        ? null
        : {
            'event_id': published['event_id'],
            'execution_id': published['execution_id'],
            'published_at': published['queued_at'],
            'subscriptions_targeted': deliveries.length,
          },
    'last_delivery': deliveredEntries.isEmpty
        ? null
        : {
            'at': deliveredEntries.first.d['delivered_at'],
            'http_status': deliveredEntries.first.d['last_status'],
            // A receipt by a subscription that is no longer the active one
            // does not vouch for the current callback.
            'by_active_subscription': active.any(
              (x) => x['id'] == deliveredEntries.first.id,
            ),
          },
    'deliveries_failed': failed.length,
    'deliveries_not_sent': notSent.length,
    'last_failure': failing == null
        ? null
        : {
            'state': failing['state'],
            'http_status': failing['last_status'],
            'attempts': failing['attempts'],
            'next_attempt_at': failing['next_attempt_at'],
          },
    'last_acknowledged_at': ack,
    'last_delivery_error': lastError,
    'deliveries_pending': pending.length,
    'last_review': lastReview == null
        ? null
        : {
            'execution_id': reviewedExec,
            'status': lastReview['status'],
            'acceptance_met': lastReview['acceptance_met'],
            'at': lastReview['at'],
          },
    'continuation': cont == null
        ? null
        : {'state': cont.state, 'blocked_because': cont.blockedBecause, 'blocked_by': cont.toJson()['blocked_by'], 'blocked_actor': cont.blockedActor},
  };
}

/// Whether the project's latest completion reached ChatGPT, from persisted
/// facts only. Each stage is separate: publication is the Bridge's own
/// record; delivery is the webhook endpoint answering (receipt, not a
/// review); "read" is ChatGPT fetching the event; the review is the recorded
/// decision; the owner report is ChatGPT's statement that it posted one.
Map<String, Object?>? _notificationHealth(
  MonitorService s,
  String projectId,
  Execution? latest,
  String subscription,
) {
  if (latest == null) return null;
  final eventId = eventIdFor(latest.id);
  final record = s.completions?.read(latest);
  final out = s.mcpOutbox?.read(eventId);
  final activeIds = {
    for (final x in s.mcpSubscriptions?.summary() ?? const [])
      if (x['project_id'] == projectId && x['state'] == 'active') '${x['id']}',
  };
  // With a subscription active now, only its own delivery vouches for the
  // current callback; an earlier subscription's receipt does not.
  final deliveries = [
    for (final en in ((out?['deliveries'] as Map?) ?? const {}).entries)
      if (subscription != 'subscribed' || activeIds.contains('${en.key}'))
        ((en.value as Map)['state'] as String?) ?? 'pending',
  ];
  final String delivery;
  if (record == null) {
    delivery = 'evidence_not_final';
  } else if (out == null) {
    delivery = 'not_recorded';
  } else if (deliveries.isEmpty) {
    delivery = subscription == 'subscribed'
        ? 'not_targeted'
        : 'no_subscription';
  } else if (deliveries.contains('failed')) {
    delivery = 'failed';
  } else if (deliveries.contains('pending')) {
    delivery = 'pending';
  } else if (deliveries.contains('delivered')) {
    delivery = 'receipt_confirmed';
  } else {
    delivery = 'not_sent';
  }
  final review = '${s.completions?.reviewOf(latest)['status'] ?? 'unknown'}';
  final report = (record?['owner_report'] as Map?)?.cast<String, Object?>();
  final readAt = s.events?.read(eventId)?['acknowledged_at'];
  // ChatGPT's own report ends the need for an owner action.
  final unreviewed = review == 'not_reviewed' && report == null;
  final undelivered = const {
    'no_subscription',
    'not_targeted',
    'failed',
    'not_recorded',
    'not_sent',
  }.contains(delivery);
  final String? action;
  if (!unreviewed || latest.state == ExecutionState.cancelled) {
    action = null;
  } else {
    action = switch (delivery) {
      'no_subscription' =>
        'No ChatGPT subscription exists for this project, so ChatGPT was '
            'not woken. In a ChatGPT Work chat, subscribe to '
            'execution.completed with project_id $projectId (after '
            'refreshing the connector); the Bridge then offers this '
            'completion once. Until then ChatGPT can review it with '
            'get_pending_handoff.',
      'not_targeted' =>
        'The completion was published before the current subscription '
            'existed. It is offered when the subscription is created or the '
            'Bridge restarts; ChatGPT can review it now with '
            'get_pending_handoff.',
      'failed' || 'not_sent' =>
        'Delivery to ChatGPT did not succeed. The completion is still '
            'reviewable through get_pending_handoff; check the delivery '
            'error and the subscription.',
      'pending' => 'Delivery to ChatGPT is being retried.',
      'receipt_confirmed' when readAt == null =>
        'ChatGPT\'s endpoint received the event; no review is recorded yet.',
      _ => null,
    };
  }
  return {
    'execution_id': latest.id,
    'event_id': eventId,
    'completed_at': latest.finishedAt?.toUtc().toIso8601String(),
    'publication': record == null
        ? 'evidence_not_final'
        : out == null
        ? 'not_recorded'
        : 'published',
    'subscription': subscription,
    'delivery': delivery,
    'read_by_chatgpt_at': readAt,
    'review': review,
    'owner_report': report == null ? 'not_reported' : 'reported_by_chatgpt',
    'owner_report_at': report?['at'] ?? report?['recorded_at'],
    'needs_owner_action': unreviewed && undelivered,
    'recommended_action': action,
  };
}
