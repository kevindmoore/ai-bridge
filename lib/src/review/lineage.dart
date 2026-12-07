import '../execution/execution.dart';
import '../execution/manager.dart';

/// Whether a Claude Code process was ever launched for [e]. A launch that was cancelled while queued, or that failed
/// before its process was spawned (a refused subscription check, a gate, a crash of the Bridge itself) did no work: it
/// has no start time and no pid. It is a diagnostic record of an attempt, never a predecessor, never a "successor that
/// already exists" and never a use of an owner authorization.
bool didStart(Execution e) =>
    e.startedAt != null || e.pid != null || e.processEndedAt != null;

/// A finished execution that actually ran. Review obligations belong to these.
bool isFinishedWork(Execution e) => !isActive(e.state) && didStart(e);

/// A launch that finished without ever starting a process (the interrupted-launch case).
bool isAbandonedLaunch(Execution e) => !isActive(e.state) && !didStart(e);

/// Whether [e] counts as the one successor of its predecessor: it is queued or running, or it really ran. An abandoned
/// launch does not, so the same continuation can be launched again.
bool occupiesSuccessorSlot(Execution e) => isActive(e.state) || didStart(e);

/// The execution a successor of [projectId] must follow: the newest finished execution that really ran. With an
/// effort root, only executions in that effort's own chain (descended from the root through `follows_execution_id`)
/// count, so an unrelated manual, stray or other-effort run never becomes an effort's predecessor.
Execution? lineageHead(
  ExecutionManager manager,
  String projectId, {
  String? effortRootId,
}) {
  for (final e in manager.recent(projectId, limit: null)) {
    if (!isFinishedWork(e)) continue;
    if (effortRootId == null || inChain(manager, e, effortRootId)) return e;
  }
  return null;
}

/// Whether [e] is [rootId] or descends from it by follows links.
bool inChain(ExecutionManager manager, Execution e, String rootId) {
  final seen = <String>{};
  Execution? cur = e;
  while (cur != null && cur.projectId == e.projectId && seen.add(cur.id)) {
    if (cur.id == rootId) return true;
    final prev = cur.followsExecutionId;
    cur = prev == null ? null : manager.get(prev);
  }
  return false;
}

/// The successor of [predecessor] that occupies its single slot, or null.
Execution? occupyingSuccessor(
  ExecutionManager manager,
  Execution predecessor,
) => manager
    .recent(predecessor.projectId, limit: null)
    .where(
      (x) => x.followsExecutionId == predecessor.id && occupiesSuccessorSlot(x),
    )
    .firstOrNull;

/// Abandoned launches newer than [head]: shown as diagnostics so an interrupted launch is visible and recoverable, never
/// as the project's latest work.
List<Execution> abandonedAfter(
  ExecutionManager manager,
  String projectId,
  Execution? head,
) => [
  for (final e in manager.recent(projectId, limit: null))
    if (isAbandonedLaunch(e) &&
        (head == null || e.createdAt.isAfter(head.createdAt)))
      e,
];
