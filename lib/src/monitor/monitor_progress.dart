import '../execution/execution.dart';
import '../review/bridge_constants.dart';
import '../security/redact.dart';
import 'evidence_reconciliation.dart';
import 'monitor_activity.dart';
import 'monitor_criteria.dart';
import 'monitor_metrics.dart';

/// Milestone states shown on the dashboard.
const milestoneStates = [
  'pending',
  'in_progress',
  'completed',
  'failed',
  'blocked',
  'skipped',
];

/// Milestone progress for one execution, derived from what the bridge
/// already records: the assignment (objective and acceptance criteria
/// registered at launch), the execution lifecycle, the parsed stream, the
/// bridge's evidence (before/after snapshots, STATUS.md, verify commands)
/// and ChatGPT's recorded review. A milestone completes only on that
/// evidence, never on Claude's own report. Progress is a count of
/// completed milestones; elapsed time is reported separately and is
/// never turned into a percentage.
Map<String, Object?> executionProgress({
  required Execution e,
  required ExecutionMetrics m,
  required List<Map<String, Object?>> checks,
  required List<Map<String, Object?>> unresolved,
  required List<Map<String, Object?>> problems,
  required Map<String, Object?> evidence,
  required Map? review,
  List<Map<String, Object?>> errorItems = const [],
  required String? statusFile,
  required bool? processAlive,
  required DateTime? lastStreamWrite,
  String? decisionBlocker,
  DateTime? now,
}) {
  final at = now ?? DateTime.now().toUtc();
  final lifecycle = e.lifecycle;
  final ended = !isActive(e.state);
  final criteria = parseCriteria(e.acceptanceCriteria);
  final objective = e.objective?.trim();
  final statusEdited =
      statusFile != null &&
      m.filesEditedByTools.any(
        (f) => f == statusFile || f.endsWith('/$statusFile'),
      );
  final statusChanged = (evidence['status_file'] as Map?)?['changed'] as bool?;
  final claude = (evidence['claude'] as Map?) ?? const {};
  final report =
      (claude['final_response'] as String?) ??
      (ended ? m.finalEvent?.detail : null);
  final start = e.startedAt;
  final end = e.finishedAt ?? e.processEndedAt;
  final elapsed = start == null ? null : (end ?? at).difference(start);
  final time = {
    'elapsed_ms': elapsed?.inMilliseconds,
    'limit_minutes': e.deadlineMinutes,
    'stopped': end != null,
    'note': 'Elapsed time against the limit; it does not measure completion.',
  };
  final base = {
    'objective': objective == null || objective.isEmpty
        ? null
        : redact(objective),
    'time': time,
    'tests': _tests(checks, unresolved, review, errorItems),
    'blockers': _blockers(e, problems, unresolved, decisionBlocker),
    'last_progress_at': m.updates.lastProgressAt,
    'last_progress': m.updates.lastProgress,
    'inactivity': _inactivity(e, m, processAlive, lastStreamWrite, at),
    'updates': m.updates.entries,
    'updates_total': m.updates.total,
  };
  if ((objective == null || objective.isEmpty) && criteria.isEmpty) {
    return {
      ...base,
      'structure': 'unavailable',
      'unavailable_reason':
          'This execution was started without a recorded objective and '
          'acceptance criteria, so its milestones are unknown.',
      'criteria': const [],
    };
  }
  final milestones = [
    _milestone(
      'registered',
      'Assignment registered',
      'completed',
      '${criteria.length} acceptance criteria recorded at launch',
      e.createdAt.toIso8601String(),
    ),
    _launched(e),
    _changes(e, m, evidence, ended),
    _testsMilestone(checks, unresolved, ended, lifecycle, reconcileEvidence(checks, review: review, errors: errorItems)),
    if (statusFile != null)
      _status(statusFile, ended, statusChanged, statusEdited, evidence),
    _finished(e, claude),
    _verification(e, evidence, lifecycle),
    _reviewMilestone(e, evidence, review, decisionBlocker),
  ];
  // The newest work milestone under way; the run itself only when no work
  // milestone has started yet.
  final working = milestones.where((x) => x['state'] == 'in_progress');
  final current =
      (working.where((x) => x['id'] != 'finished').lastOrNull ??
      working.firstOrNull)?['title'];
  int count(String s) => milestones.where((x) => x['state'] == s).length;
  return {
    ...base,
    'structure': 'milestones',
    'milestones': milestones,
    'completed': count('completed'),
    'failed': count('failed'),
    'blocked': count('blocked'),
    'total': milestones.length,
    'current_milestone': current,
    'criteria': criteriaStatus(
      criteria: criteria,
      ended: ended && e.lifecycle != 'finalizing',
      finalReport: report,
      statusFile: statusFile,
      statusChanged: statusChanged,
      statusEdited: statusEdited,
      checks: checks,
      unresolved: unresolved,
      review: review,
    ),
  };
}

Map<String, Object?> _milestone(
  String id,
  String title,
  String state,
  String detail, [
  String? at,
]) => {'id': id, 'title': title, 'state': state, 'detail': detail, 'at': ?at};

Map<String, Object?> _launched(Execution e) {
  final agentName = agentDisplayName(e.agent);
  final t = e.agent == AgentIds.agy
      ? '$agentName launched with local account'
      : '$agentName launched on the verified subscription';
  if (e.auth?['ok'] == false) {
    return _milestone('launched', t, 'failed', 'Refused: ${e.auth?['reason']}');
  }
  if (e.startedAt == null) {
    return isActive(e.state)
        ? _milestone(
            'launched',
            t,
            'in_progress',
            e.state == ExecutionState.queued && e.heldReason != null
                ? 'Held before launch: ${e.heldReason}'
                : 'Snapshotting and launching',
          )
        : _milestone('launched', t, 'failed', 'Never started');
  }
  return _milestone(
    'launched',
    t,
    'completed',
    '${e.auth?['reason'] ?? 'auth checked'} (pid ${e.pid ?? '?'})',
    e.startedAt!.toIso8601String(),
  );
}

Map<String, Object?> _changes(
  Execution e,
  ExecutionMetrics m,
  Map<String, Object?> evidence,
  bool ended,
) {
  const t = 'Code changes';
  final edited = m.filesEditedByTools.length;
  final snap = evidence['git'] as Map?;
  if (snap != null && snap['available'] == true) {
    final n = ((snap['changed_files'] as List?) ?? const []).length;
    return n > 0
        ? _milestone(
            'changes',
            t,
            'completed',
            '$n file(s) changed in the bridge\'s before/after snapshot',
          )
        : _milestone(
            'changes',
            t,
            'skipped',
            'No change in the bridge snapshot',
          );
  }
  if (ended && e.lifecycle != 'finalizing') {
    return _milestone(
      'changes',
      t,
      edited > 0 ? 'failed' : 'skipped',
      edited > 0
          ? 'The run ended before the bridge snapshot confirmed $edited edited file(s)'
          : 'No file was edited',
    );
  }
  return edited == 0
      ? _milestone('changes', t, 'pending', 'No file edited yet')
      : _milestone(
          'changes',
          t,
          'in_progress',
          '$edited file(s) edited so far; confirmed by the final snapshot',
        );
}

Map<String, Object?> _testsMilestone(
  List<Map<String, Object?>> checks,
  List<Map<String, Object?>> unresolved,
  bool ended,
  String lifecycle,
  Map<String, Object?> reconciliation,
) {
  const t = 'Tests and checks';
  final verified = checks
      .where((c) => c['status'] == 'passed' || c['status'] == 'failed')
      .length;
  // The same classification the details screen and the connector show: each failure counted once, in one class.
  final counts = (reconciliation['counts'] as Map).cast<String, int>();
  final open = counts['current_failures']! + counts['other_errors']!;
  final summary =
      '${checks.length} run(s): $verified with a verified outcome, '
      '${counts['current_failures']} current failure(s) without a covering later pass or verified baseline, '
      '${counts['baseline_failures']} verified baseline failure(s), '
      '${counts['corrected_failures']} corrected, '
      '${counts['unknown_checks']} unknown, '
      '${counts['other_errors']} other unresolved error(s)';
  if (checks.isEmpty) {
    return ended
        ? _milestone('tests', t, 'skipped', 'No test or check was run')
        : _milestone('tests', t, 'pending', 'No test or check run yet');
  }
  if (!ended) return _milestone('tests', t, 'in_progress', summary);
  if (open > 0) return _milestone('tests', t, 'failed', summary);
  final passed = checks.where((c) => c['status'] == 'passed').length;
  return passed == 0
      ? _milestone('tests', t, 'failed', '$summary; none passed verifiably')
      : _milestone('tests', t, 'completed', summary);
}

Map<String, Object?> _status(
  String file,
  bool ended,
  bool? changed,
  bool edited,
  Map<String, Object?> evidence,
) {
  final t = '$file updated';
  if (changed == true) {
    return _milestone('status', t, 'completed', 'Changed (bridge snapshot)');
  }
  if (changed == false) {
    return _milestone('status', t, 'skipped', 'Not changed (bridge snapshot)');
  }
  if (ended && evidence.isEmpty) {
    return _milestone('status', t, 'failed', 'No bridge snapshot was taken');
  }
  return edited
      ? _milestone('status', t, 'in_progress', 'Edited; confirmed at the end')
      : _milestone('status', t, 'pending', 'Not edited yet');
}

Map<String, Object?> _finished(Execution e, Map claude) {
  final agentName = agentDisplayName(e.agent);
  final t = '$agentName run (ends cleanly)';
  if (e.state == ExecutionState.queued || e.state == ExecutionState.running) {
    return _milestone('finished', t, 'in_progress', 'Running');
  }
  final why = e.timedOut
      ? 'Stopped at the time limit'
      : e.cancelRequested
      ? 'Cancelled'
      : e.interrupted
      ? 'Interrupted (the process vanished without an exit record)'
      : e.exitCode != 0
      ? 'Exited with code ${e.exitCode}'
      : claude['is_error'] == true
      ? '$agentName reported an error (${claude['result_subtype']})'
      : null;
  return _milestone(
    'finished',
    t,
    why == null ? 'completed' : 'failed',
    why ?? 'Exited 0',
    e.processEndedAt?.toIso8601String(),
  );
}

Map<String, Object?> _verification(
  Execution e,
  Map<String, Object?> evidence,
  String lifecycle,
) {
  const t = 'Bridge evidence collected and verified';
  if (lifecycle == 'finalizing') {
    return _milestone('verification', t, 'in_progress', 'Collecting evidence');
  }
  if (isActive(e.state)) {
    return _milestone(
      'verification',
      t,
      'pending',
      'After ${agentDisplayName(e.agent)} exits',
    );
  }
  if (evidence.isEmpty) {
    return _milestone('verification', t, 'failed', 'No evidence was collected');
  }
  final verify = ((evidence['bridge_verify_commands'] as List?) ?? const [])
      .whereType<Map>();
  final failed = verify.where((v) => v['exit_code'] != 0).length;
  return _milestone(
    'verification',
    t,
    failed > 0 ? 'failed' : 'completed',
    verify.isEmpty
        ? 'Evidence collected; no bridge verify commands are configured'
        : '${verify.length - failed} of ${verify.length} bridge verify command(s) passed',
    e.finishedAt?.toIso8601String(),
  );
}

Map<String, Object?> _reviewMilestone(
  Execution e,
  Map<String, Object?> evidence,
  Map? review,
  String? decisionBlocker,
) {
  const t = 'Independent ChatGPT review';
  if (isActive(e.state) || evidence.isEmpty) {
    return _milestone('review', t, 'pending', 'After the bridge finalizes');
  }
  final status = review?['status'];
  if (status == 'needs_correction') {
    return _milestone('review', t, 'failed', 'Needs correction', review?['at']);
  }
  if (status == 'reviewed') {
    if (decisionBlocker != null) {
      return _milestone('review', t, 'blocked', decisionBlocker, review?['at']);
    }
    final met = review?['acceptance_met'];
    return _milestone(
      'review',
      t,
      'completed',
      met == true
          ? 'Reviewed; ChatGPT recorded acceptance as met'
          : met == false
          ? 'Reviewed; ChatGPT recorded acceptance as NOT met'
          : 'Reviewed',
      review?['at'],
    );
  }
  return _milestone('review', t, 'pending', 'Awaiting ChatGPT review');
}

Map<String, Object?> _tests(
  List<Map<String, Object?>> checks,
  List<Map<String, Object?>> unresolved,
  Map? review,
  List<Map<String, Object?>> errorItems,
) {
  int n(String s) => checks.where((c) => c['status'] == s).length;
  // Case counts only from a finished run whose own summary or JSON report
  // gave them; a command still running reports nothing yet.
  final reconciliation = reconcileEvidence(checks, review: review, errors: errorItems);
  final counted = checks.lastWhere(
    (c) =>
        c['kind'] == 'test' &&
        (c['status'] == 'passed' || c['status'] == 'failed') &&
        (c['passed'] != null || c['failed'] != null),
    orElse: () => const {},
  );
  int v(String k) => (counted[k] as int?) ?? 0;
  return {
    'runs': checks.length,
    'passed': n('passed'),
    'failed': n('failed'),
    'unknown': n('unknown') + n('command_error'),
    'running': n('running'),
    // Current failures, each counted once; the raw (pre-reconciliation) count stays available beside it.
    'unresolved_failures': (reconciliation['counts'] as Map)['current_failures'],
    'unresolved_failures_raw': unresolved.length,
    'reconciliation': reconciliation,
    'latest_cases': counted.isEmpty
        ? null
        : {
            'passed': v('passed'),
            'failed': v('failed'),
            'skipped': v('skipped'),
            'total': v('passed') + v('failed') + v('skipped'),
            'command': counted['command'],
            'basis': counted['basis'],
          },
    'live_cases_note':
        'Case counts appear when a test command finishes: commands '
        'report output only when they finish.',
  };
}

List<Map<String, Object?>> _blockers(
  Execution e,
  List<Map<String, Object?>> problems,
  List<Map<String, Object?>> unresolved,
  String? decisionBlocker,
) => [
  if (e.auth?['ok'] == false)
    {'kind': 'auth', 'text': 'Launch refused: ${e.auth?['reason']}'},
  if (e.timedOut) {'kind': 'time_limit', 'text': 'Stopped at the time limit'},
  for (final p in problems.where((p) => p['type'] == 'permission_denial'))
    {
      'kind': 'permission_denial',
      'text': 'Permission denied: ${p['target'] ?? p['tool']}',
      'seq': p['seq'],
    },
  for (final f in unresolved)
    {
      'kind': 'failure',
      'text':
          '${f['kind'] == 'test' ? 'Failing tests' : 'Failing ${f['kind']}'}: '
          '${f['command']}',
      'seq': f['result_seq'] ?? f['seq'],
    },
  if (decisionBlocker != null)
    {'kind': 'user_decision', 'text': decisionBlocker},
];

/// Extended silence while the process is alive is reported as such, with
/// what is known (a long command, a turn end); it is never called a hang.
Map<String, Object?>? _inactivity(
  Execution e,
  ExecutionMetrics m,
  bool? alive,
  DateTime? lastWrite,
  DateTime now,
) {
  if (e.state != ExecutionState.running || alive != true || lastWrite == null) {
    return null;
  }
  final quiet = now.difference(lastWrite);
  if (quiet < quietThreshold) return null;
  final tool = m.runningTool;
  final agentName = agentDisplayName(e.agent);
  return {
    'minutes': quiet.inMinutes,
    'since': lastWrite.toIso8601String(),
    'text': tool == null
        ? 'No new events for ${quiet.inMinutes} minutes while the $agentName '
              'process is alive.'
        : 'No new events for ${quiet.inMinutes} minutes; ${tool.title} is '
              'still running.',
    'note':
        'This alone does not mean the run is stuck: commands report their '
        'output only when they finish.',
  };
}
