import '../review/bridge_constants.dart';
import 'monitor_classify.dart';
import 'monitor_metrics.dart';

/// No new stream events for this long, with the process alive and no tool
/// running, is reported as extended inactivity, never as a hang. Long tool
/// calls are shown as still running with their duration.
const quietThreshold = Duration(minutes: 10);

/// Tool calls running longer than this are flagged as long-running.
const longRunningThreshold = Duration(minutes: 2);

/// What the agent is doing now, derived from the execution manager's
/// lifecycle (authoritative) and the latest real stream events.
Map<String, Object?>? currentActivity({
  required ExecutionMetrics m,
  required String lifecycle,
  required bool? processAlive,
  required String? managerPhase,
  required DateTime? lastStreamWrite,
  String? agent,
  DateTime? now,
  // Why a queued execution is held by the launch gate, or null while it is still being prepared.
  String? heldReason,
}) {
  final at = now ?? DateTime.now().toUtc();
  final agentName = agentDisplayName(agent);
  switch (lifecycle) {
    case 'queued' when heldReason != null:
      return {
        'kind': 'held',
        'title': 'Held before launch: $heldReason',
        'target': 'Nothing has started; the assignment stays queued and launches when the hold clears.',
        'phase': 'Held',
      };
    case 'queued':
      return {
        'kind': 'preparing',
        'title': 'Preparing: snapshotting the working tree and launching',
        'phase': 'Preparing',
      };
    case 'finalizing':
      return {
        'kind': 'finalizing',
        'title': managerPhase == 'verifying'
            ? 'Finalizing: running the bridge verification commands'
            : 'Finalizing: collecting evidence (git snapshot, STATUS.md)',
        'target': '$agentName has exited; the result is not final yet.',
        'phase': 'Evidence collection',
      };
    case 'completed':
    case 'failed':
    case 'cancelled':
    case 'interrupted':
      return {
        'kind': 'ended',
        'title': switch (lifecycle) {
          'completed' => 'Execution completed',
          'failed' => 'Execution failed',
          'cancelled' => 'Execution cancelled',
          _ => 'Execution interrupted',
        },
        'phase': 'Finished',
      };
  }
  if (processAlive == false) {
    return {
      'kind': 'warning',
      'title': '$agentName process is not running',
      'target': 'The bridge will reconcile the execution state shortly.',
    };
  }
  final tool = m.runningTool;
  if (tool != null) {
    final since = DateTime.tryParse(tool.ts ?? '');
    final runningFor = since == null ? null : at.difference(since);
    // The agent's own one-line description of a shell command (a
    // structured field of the call) reads better than the command; the
    // command itself stays available as technical detail.
    final described = tool.tool == 'Bash' && (tool.detail ?? '').isNotEmpty;
    return {
      'kind': 'tool',
      'title': described ? tool.detail : tool.title,
      if (described) 'category': tool.title,
      'target': tool.target,
      'tool': tool.tool,
      'agent': tool.agent,
      'since': tool.ts,
      'phase': phaseOf(tool.cat) ?? tool.tool,
      if (runningFor != null && runningFor > longRunningThreshold)
        'long_running': true,
      if (tool.tool == 'Bash')
        'note': '$agentName reports command output when the command finishes.',
      if (m.runningTools > 1) 'also_running': m.runningTools - 1,
    };
  }
  if (m.finalEvent != null) {
    return {
      'kind': 'turn_complete',
      'title': 'Turn complete; the process is still running',
      'target':
          '$agentName may be waiting for background work or a scheduled '
          'wake-up before continuing.',
      'phase': m.phase(),
    };
  }
  final sub = m.subagents.latestRunning();
  if (sub != null) {
    return {
      'kind': 'subagent',
      'title': 'Subagent working: ${sub['description'] ?? sub['type'] ?? ''}',
      'target': sub['last_activity'],
      'agent': sub['type'],
      'phase': 'Delegated to subagent',
    };
  }
  final quietFor = lastStreamWrite == null
      ? null
      : at.difference(lastStreamWrite);
  if (quietFor != null && quietFor > quietThreshold) {
    return {
      'kind': 'quiet',
      'title':
          'No new events for ${quietFor.inMinutes} minutes while the process '
          'is alive',
      'target':
          'Extended inactivity, not necessarily a hang: $agentName may be '
          'waiting on background work.',
      'since': lastStreamWrite!.toIso8601String(),
      'phase': m.phase(),
    };
  }
  final last = m.lastEvent;
  if (last == null) {
    return {'kind': 'starting', 'title': 'Starting $agentName'};
  }
  if (last.kind == 'result' && last.outcome?.status == 'failed') {
    return {
      'kind': 'thinking',
      'title': 'Last check failed; $agentName is deciding its next step',
      'target': last.target,
      'phase': m.phase(),
    };
  }
  return {
    'kind': 'thinking',
    'title': last.kind == 'message'
        ? 'Writing a response'
        : 'Thinking (no tool running)',
    'since': last.ts ?? lastStreamWrite?.toIso8601String(),
    'phase': m.phase(),
  };
}
