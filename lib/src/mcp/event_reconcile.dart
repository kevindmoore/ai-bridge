import '../review/lineage.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../review/completion.dart';
import '../review/completion_events.dart' show eventIdFor;
import 'mcp_event_outbox.dart';

/// Delivers a project's latest unreviewed completion to a subscription that
/// became active after the completion was published.
///
/// MCP Events never replays what happened before a subscription, so a
/// project that was completed before its subscription existed would
/// otherwise wait for someone to ask. This sends the original event (same
/// event id; the receiver de-duplicates by it) to the subscriptions that were
/// not part of it, and nothing else:
///
/// * only the project's latest finished execution (never a backlog);
/// * only while it is unreviewed, has no successor, is not owner-cancelled
///   and ChatGPT has not already posted its report;
/// * the outbox adds a delivery only for a subscription not yet included, so
///   a repeat (refresh, restart) sends nothing twice.
///
/// It records no review, acceptance or acknowledgement and starts no
/// execution. Returns the event id it offered, or null when nothing is due.
Future<String?> reconcileMissedCompletion(
  String projectId, {
  required ExecutionManager executions,
  required CompletionStore completions,
  required McpEventOutbox outbox,
}) async {
  if (executions.activeFor(projectId) != null) return null;
  final latest = executions.recent(projectId, limit: 50);
  if (latest.isEmpty) return null;
  final e = latest.first;
  if (isActive(e.state) || e.state == ExecutionState.cancelled) return null;
  final record = completions.read(e);
  if (record == null || record['owner_report'] != null) return null;
  if (completions.reviewOf(e)['status'] != 'not_reviewed') return null;
  if (latest.any((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))) return null;
  final id = eventIdFor(e.id);
  final before = _states(outbox.read(id));
  await outbox.enqueue(e);
  final after = _states(outbox.read(id));
  final offered = after.keys.any(
    (k) => before[k] == null || before[k] == 'not_sent',
  );
  return offered ? id : null;
}

Map<String, String> _states(Map<String, Object?>? r) => {
  for (final en in ((r?['deliveries'] as Map?) ?? const {}).entries)
    '${en.key}': '${(en.value as Map)['state']}',
};
