import '../config.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../projects/status.dart';
import '../review/bridge_constants.dart';
import '../security/redact.dart';
import 'monitor_artifacts.dart';
import 'monitor_files.dart';
import 'monitor_tracker.dart';

final _blocker = RegExp(
  r'block|regression|fail|not (yet )?(verified|pass)|unresolved|broken',
  caseSensitive: false,
);
final _decision = RegExp(
  r'decision|decide|authori[sz]|approv|human|sign-?off|permission',
  caseSensitive: false,
);
final _next = RegExp(
  r'remaining|next action|next step|recommended next|todo|follow-?up',
  caseSensitive: false,
);

/// The completion summary for a finished execution, assembled only from the
/// bridge's own evidence: execution record, evidence.json, task-scoped git
/// snapshots, observed check results and the configured STATUS.md.
Future<Map<String, Object?>> finalResults({
  required Execution e,
  required ExecutionTracker t,
  required ExecutionManager manager,
  required FileChangeTracker files,
  required List<Map<String, Object?>> checks,
  required List<Map<String, Object?>> problems,
}) async {
  final active = isActive(e.state);
  final project = manager.config.project(e.projectId);
  final ev = manager.readEvidence(e) ?? const <String, Object?>{};
  final claude = (ev['claude'] as Map?) ?? const {};
  final start = e.startedAt;
  final end = e.finishedAt ?? e.processEndedAt;
  final finalText =
      claude['final_response'] as String? ?? t.metrics.finalEvent?.detail;
  return {
    'available': !active,
    'outcome': {
      'lifecycle': e.lifecycle,
      'started_at': start?.toIso8601String(),
      'process_ended_at': e.processEndedAt?.toIso8601String(),
      'finished_at': e.finishedAt?.toIso8601String(),
      'duration_ms': start != null && end != null
          ? end.difference(start).inMilliseconds
          : null,
      'model': claude['model'] ?? t.metrics.model,
      'exit_code': e.exitCode,
      'result_subtype': claude['result_subtype'],
      'turns': claude['num_turns'],
      // Claude Code's own usage estimate; not an invoice or actual charge.
      'estimated_cost_usd': claude['total_cost_usd'],
      'auth': e.auth,
      'init_api_key_source': t.metrics.apiKeySource,
      'finalized': !active && ev.isNotEmpty,
      'finalization_note': active
          ? (e.lifecycle == 'finalizing'
                ? '${agentDisplayName(e.agent)} has exited; the bridge is still collecting evidence.'
                : 'The execution is still running.')
          : (ev.isEmpty
                ? 'No evidence file was written (the execution never started '
                      'or was interrupted before evidence collection).'
                : null),
      'error': e.error == null ? null : redact(e.error!),
    },
    'claude_summary': {
      'text': finalText == null ? null : redact(finalText),
      'note':
          '${agentDisplayName(e.agent)}\'s own report of its work. It is not independently '
          'verified; compare it with the changes and checks below.',
    },
    'changes': await files.changes(e),
    'validation': _validation(checks, t, ev, project),
    'status_md': _statusMd(e, ev, project),
    'artifacts': artifactList(e),
    'permission_denials': [
      for (final p in problems)
        if (p['type'] == 'permission_denial') p,
    ],
    'remaining_problems': {
      for (final p in problems) '${p['type']}': 0,
    }.map((k, _) => MapEntry(k, problems.where((p) => p['type'] == k).length)),
  };
}

Map<String, Object?> _validation(
  List<Map<String, Object?>> checks,
  ExecutionTracker t,
  Map<String, Object?> ev,
  ProjectConfig? project,
) {
  List<Map<String, Object?>> ofKind(String kind) =>
      checks.where((c) => c['kind'] == kind).toList();
  final verify = (ev['bridge_verify_commands'] as List?) ?? const [];
  return {
    'tests': ofKind('test'),
    'checks': ofKind('validate'),
    'builds': ofKind('build'),
    'outstanding_failures': t.metrics.outstandingFailures(checks),
    'bridge_verify_commands': verify,
    'not_run': [
      if (ofKind('test').isEmpty)
        'No test command was observed in this execution.',
      if (ofKind('validate').isEmpty)
        'No analyze or format check was observed in this execution.',
      if (project != null && project.verifyCommands.isEmpty)
        'No bridge verification commands are configured for this project, '
            'so the bridge did not re-run any tests itself.',
    ],
  };
}

Map<String, Object?> _statusMd(
  Execution e,
  Map<String, Object?> ev,
  ProjectConfig? project,
) {
  final sf = (ev['status_file'] as Map?) ?? const {};
  if (project == null) return {'available': false};
  final snap = StatusSnapshot.read(project);
  if (!snap.exists) {
    return {'available': false, 'path': project.statusFile, 'exists': false};
  }
  final d = describeStatus(snap);
  final lines = (snap.text ?? '').split('\n');
  List<String> matching(RegExp r) => [
    for (var i = 0; i < lines.length; i++)
      if (r.hasMatch(lines[i]) && lines[i].trim().length > 3)
        'L${i + 1}: ${_clip(lines[i].trim(), 260)}',
  ].take(12).toList();
  return {
    'available': true,
    'path': project.statusFile,
    'changed_by_task': sf['changed'],
    'current_matches_task_result': sf['sha256_after'] == null
        ? null
        : sf['sha256_after'] == snap.sha256,
    'headline': d['latest_entry_headline'],
    'accomplishments': _firstEntryBullets(lines),
    'blockers': matching(_blocker),
    'decisions': matching(_decision),
    'next': matching(_next),
    'line_count': d['line_count'],
    'text': redact(snap.text!),
  };
}

/// Top-level bullet points of the newest entry (the first list block).
List<String> _firstEntryBullets(List<String> lines) {
  final out = <String>[];
  var inEntry = false;
  for (final raw in lines) {
    final line = raw.trimRight();
    if (line.startsWith('- **')) {
      if (inEntry) break;
      inEntry = true;
      continue;
    }
    if (!inEntry) continue;
    final m = RegExp(r'^\s{2,4}- (.+)$').firstMatch(line);
    if (m != null) out.add(_clip(m[1]!, 260));
    if (out.length >= 8) break;
  }
  return out;
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
