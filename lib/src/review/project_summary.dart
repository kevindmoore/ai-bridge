import 'lineage.dart';
import 'dart:convert';
import '../execution/execution.dart';
import 'completion_lifecycle.dart';
import '../execution/manager.dart';
import '../projects/status.dart';
import 'automation.dart';
import 'completion.dart';
import 'continuation_reconciler.dart';
import '../monitor/evidence_reconciliation.dart' show completionSnapshotBasis;
import 'external_progress.dart';
import 'owner_decisions.dart';

/// The one authoritative, current picture of a project for its owner: the
/// Monitor's summary card, `get_project_summary`, the handoff and the
/// owner report all read it, so they never disagree about what is running
/// or what blocks it. Built on every call from the durable records (the
/// executions, completion records, automation, continuation and decision
/// stores); nothing is cached, so it is never a stale snapshot.
///
/// It keeps four facts apart: the execution succeeded, the independent
/// review accepted it, the acceptance criteria were met, and application
/// code actually changed (a functional improvement). Tests, research and
/// notes alone are progress, never a functional improvement.
class ProjectSummaries {
  ProjectSummaries(
    this.manager, {
    required this.automation,
    required this.recordOf,
    this.reconciler,
  });

  final ExecutionManager manager;
  final AutomationControl automation;
  final Map<String, Object?>? Function(Execution e) recordOf;
  final ContinuationReconciler? reconciler;

  /// The head execution of [projectId]: the one whose evidence the summary reports on.
  Execution? headOf(String projectId) => automation.autonomy?.head(projectId) ?? lineageHead(manager, projectId);

  /// [currentEvidence] is the current reading (`reconcileEvidence`) of that head's evidence, computed by the caller; the counts
  /// read from the completion record are labelled snapshot history beside it.
  Map<String, Object?> summary(String projectId, {Map<String, Object?>? currentEvidence}) {
    final project = manager.config.project(projectId);
    if (project == null) throw ArgumentError('Unknown project "$projectId".');
    final recent = manager.recent(projectId, limit: 50);
    final active = manager.activeFor(projectId);
    final finished = recent.where((e) => !isActive(e.state)).toList();
    final latest = automation.autonomy?.head(projectId) ?? lineageHead(manager, projectId);
    final record = latest == null ? null : recordOf(latest);
    final review = (record?['review'] as Map?) ?? const {};
    // The latest independent review recorded on any finished execution.
    final reviewed = finished
        .map((e) => (e, (recordOf(e)?['review'] as Map?) ?? const {}))
        .where(
          (x) =>
              x.$2['status'] == 'reviewed' ||
              x.$2['status'] == 'needs_correction',
        )
        .firstOrNull;
    final cont = automation.continuation.evaluate(projectId);
    final successor = latest == null
        ? null
        : recent.where((x) => x.followsExecutionId == latest.id && occupiesSuccessorSlot(x)).firstOrNull;
    // The continuation pass's assessment, judged now (its file is history).
    final now = reconciler?.assess(projectId);
    final recorded = reconciler?.read(projectId) ?? const {};
    final scope = record?['change_scope'] as Map?;
    final accepted =
        review['status'] == 'reviewed' && review['acceptance_met'] == true;
    final improvement = _lastImprovement(finished);
    final decisions =
        automation.autonomy?.decisions?.open(projectId) ?? const [];
    final risks = <String>[
      ?cont?.evidenceConflict,
      for (final x in (record?['unresolved_items'] as List?) ?? const [])
        '${(x as Map)['title']}',
      for (final x in (review['open_issues'] as List?) ?? const []) '$x',
    ];
    final status = StatusSnapshot.read(project);
    final verification = (record?['verification'] as Map?) ?? const {};
    final continuationState = now?['state'] ?? cont?.state;
    final repository = ExternalProgress.assess(
      projectPath: project.path,
      // A cancelled/misrouted attempt must not hide repository work that
      // happened after the preceding substantive Bridge execution.
      latestFinished: finished.where((e) => e.state != ExecutionState.cancelled).firstOrNull,
      executionActive: active != null,
    );
    final repositoryAhead = repository['newer_than_latest_execution'] == true;
    final planned = automation.read(projectId)['planned'];
    // A proposal made for the latest execution predates any later external work.
    final staleProposal =
        repositoryAhead &&
        planned is Map &&
        planned['follows_execution_id'] == latest?.id;
    final control = automation.stateOf(projectId);
    final autonomous = automation.autonomy?.enabled(projectId) ?? false;
    final reason = now?['reason'] ?? cont?.blockedBecause;
    final out = <String, Object?>{
      'project': projectId,
      'project_name': project.name,
      'generated_at': DateTime.now().toUtc().toIso8601String(),
      'execution': {
        'active': active == null
            ? null
            : {
                'id': active.id,
                'objective': active.objective,
                'lifecycle': active.lifecycle,
                'started_at': active.startedAt?.toIso8601String(),
                'follows': active.followsExecutionId,
                'launch_authority': active.launchAuthority,
              },
        'latest_completed': latest == null
            ? null
            : {
                'id': latest.id,
                'objective': latest.objective,
                'outcome': latest.lifecycle,
                'finished_at': latest.finishedAt?.toIso8601String(),
              },
        'latest_finished': latest == null
            ? null
            : {
                'id': latest.id,
                'objective': latest.objective,
                'outcome': latest.lifecycle,
                'finished_at': latest.finishedAt?.toIso8601String(),
              },
        'latest_review': reviewed == null
            ? null
            : {
                'execution_id': reviewed.$1.id,
                'status': reviewed.$2['status'],
                'acceptance_met': reviewed.$2['acceptance_met'],
                'at': reviewed.$2['at'],
                'note': _clip('${reviewed.$2['note'] ?? ''}', 300),
              },
        'successor': successor == null
            ? null
            : {'id': successor.id, 'lifecycle': successor.lifecycle},
      },
      // Four separate facts about the latest finished execution.
      'outcome': latest == null
          ? null
          : {
              'execution_succeeded': latest.state == ExecutionState.completed,
              'review': switch (review['status']) {
                'reviewed' => review['acceptance_met']==true?'accepted':'reviewed',
                'needs_correction' => 'needs_correction',
                _ => 'not_reviewed',
              },
              'acceptance_met': review['acceptance_met'] == true,
              'engineering_outcome': engineeringOutcome(latest, record ?? const {}),
              'hypothesis': validRejectedExperiment(latest, record ?? const {}) ? 'rejected' : 'not_recorded',
              'candidate_disposition': (record?['review_disposition'] as Map?)?['candidate_disposition'],
              'product_improvement': validRejectedExperiment(latest, record ?? const {}) ? 'not_demonstrated' : 'not_recorded',
              'functional_improvement':
                  accepted && scope?['production_changed'] == true,
              'change_scope': scope?['summary'],
              'evidence_conflict': cont?.evidenceConflict,
            },
      'engineering': {
        'last_functional_improvement': improvement,
        'latest_change_scope': scope,
        'latest_measured': latest == null
            ? null
            : {
                'execution_id': latest.id,
                'checks_passed': verification['checks_passed'],
                'checks_failed': verification['checks_failed'],
                'domain_integrity_passed':verification['domain_checks_passed']??0,
                'unit_test_runs':verification['unit_test_runs'],
                'basis': 'completion_snapshot',
                'snapshot_note': completionSnapshotBasis['note'],
                'current_evidence': currentEvidence,
                'unresolved_errors':
                    (record?['errors'] as Map?)?['active_unresolved'],
                'expected_negative_controls':
                    (record?['errors'] as Map?)?['expected_negative_control'],
              },
        'status_md_headline': status.exists
            ? describeStatus(status)['latest_entry_headline']
            : null,
        'outstanding_risks': risks.take(10).toList(),
      },
      'automation': {
        'control': control,
        'development_effort': cont?.authority == 'autonomous' ? automation.autonomy?.read(projectId)['development_effort'] : null,
        'post_review': automation.postReviewStatus(projectId),
        'max_task_minutes': automation.autonomy?.read(projectId)['max_task_minutes'] ?? project.claude.maxDurationMinutes,
        'batch': automation.batches?.active(projectId)?.toJson(),
        'autonomous': autonomous,
        // Enabled automation is not autonomous development: `operating_mode`
        // names which one is operating, `cycle_state` where this project is.
        'operating_mode': switch (control) {
          'paused' => 'paused',
          'stopped' => 'stopped',
          _ => cont?.authority=='experiment'?'experiment':cont?.authority == 'batch' ? 'batch' : autonomous ? 'autonomous' : 'manual',
        },
        'operating_label': switch (control) {
          'paused' => 'Automation paused',
          'stopped' => 'Automation stopped',
          _ =>
            cont?.authority=='experiment'?'Owner-authorized bounded experiment; no project-wide autonomy or production adoption granted':cont?.authority == 'batch' ? 'Owner-authorized finite batch' : autonomous
                ? 'Autonomous development authorized'
                : 'Automation enabled, manual authority: each new assignment needs owner approval',
        },
        'cycle_state': active != null && active.lifecycle == 'queued'
            ? (active.followsExecutionId != null
                  ? 'queued_successor'
                  : 'queued')
            : active != null && active.followsExecutionId != null
            ? 'executing_successor'
            : latest?.state == ExecutionState.cancelled && active == null
            ? 'cancelled'
            : _cycleState(
          active: active != null,
          continuation: '$continuationState',
          accepted: accepted,
        ),
        'proposal_stale_against_repository': staleProposal,
        'authority': cont?.authority,
        'progressing': active != null && active.lifecycle != 'queued',
        'continuation_state': continuationState,
        'why_not_running': active == null ? reason : null,
        'blocked_by': active == null ? (now?['blocked_by']) : null,
        // Who acts next and why, from the same pass the Monitor and the connector both read.
        'next_actor': now?['next_actor'],
        'next_actor_reason': reason,
        'since': recorded['state'] == continuationState
            ? recorded['since']
            : null,
        'next': cont?.planned == null
            ? (cont?.kind == null ? null : '${cont!.kind} cycle (not planned)')
            : '${staleProposal ? '(predates ${describeExternal(repository)} in the repository; re-plan before launching) ' : ''}'
                  '${cont!.planned!['objective']}',
        'bridge_launches': (recorded['launches'] as List?)?.length ?? 0,
      },
      'repository': repository,
      'completion_lifecycle': latest == null || record == null || !isFinishedWork(latest)
          ? null
          : completionLifecycle(latest: latest, record: record, post: automation.postReviewStatus(projectId), planned: planned is Map ? planned : null, successor: successor, continuationReason: reason, currentEvidence: currentEvidence),
      'proposed_assignment': planned,
      'continuation': cont?.toJson(),
      'owner_decisions': {
        'pending': decisions.length,
        'items': [
          for (final d in decisions)
            {
              'id': d['id'],
              'title': OwnerDecisionCenter.decisionTitle(
                '${d['operation'] ?? ''}',
              ),
              'kind': d['kind'],
              'execution_id': d['execution_id'],
              'blocks': ((d['blocks'] as List?)?.isNotEmpty ?? false)
                  ? d['blocks']
                  : 'only work that depends on it',
            },
        ],
        // A decision blocks only the work that depends on it.
        'independent_work_continues':
            const {
              'owner_judgment',
              'protected_operation',
              'owner_recovery',
            }.contains(cont?.block?.code) ==
            false,
      },
    };
    out['governance'] = project.governance.name;
    out['headline'] = _headline(out);
    out['owner_report'] = ownerReport(out);
    return out;
  }

  /// The latest accepted execution that met its criteria and changed
  /// application code, or null.
  Map<String, Object?>? _lastImprovement(List<Execution> finished) {
    for (final e in finished) {
      final r = recordOf(e) ?? const {};
      final review = (r['review'] as Map?) ?? const {};
      if (review['status'] == 'reviewed' &&
          review['acceptance_met'] == true &&
          (r['change_scope'] as Map?)?['production_changed'] == true) {
        return {
          'execution_id': e.id,
          'objective': e.objective,
          'finished_at': e.finishedAt?.toIso8601String(),
          'review_note': _clip('${review['note'] ?? ''}', 300),
        };
      }
    }
    return null;
  }

  static String _headline(Map<String, Object?> s) {
    final ex = s['execution'] as Map;
    final a = s['automation'] as Map;
    final active = ex['active'] as Map?;
    if (active != null) return '${active['lifecycle']=='queued'?'Queued':active['lifecycle']=='running'?'Running':'Finalizing'} ${active['id']}';
    final repo = s['repository'] as Map?;
    final state = _stateHeadline(a);
    final post = a['post_review'] as Map?;
    final closeout = post?['closeout_ready'] as Map?;
    final base = closeout != null
      ? 'Experiment ${closeout['execution_id']} evaluated and rejected; previous implementation preserved. Every evidence item is verified by ${(closeout['verification_runs'] as List).length} reviewed verification run(s); ChatGPT records its closeout next'
      : (s['outcome'] as Map?)?['engineering_outcome'] == 'valid_rejected_experiment'
      ? 'Experiment evaluated and rejected; previous implementation preserved. $state'
      : state;
    if (repo != null && repo['newer_than_latest_execution'] == true) {
      return '$base; repository is ahead of ${repo['latest_execution_id']}: '
          '${describeExternal(repo)} (done outside the Bridge, not reviewed)';
    }
    return base;
  }

  /// "2 commit(s) and 3 file(s) saved afterwards" for an external-progress block.
  static String describeExternal(Map repo) {
    if (repo['state'] == 'diverged') {
      return 'a history that differs from the execution\'s final commit';
    }
    final parts = [
      if (((repo['commit_count'] as int?) ?? 0) > 0)
        '${repo['commit_count']} commit(s)',
      if (((repo['uncommitted_files_saved_after'] as int?) ?? 0) > 0)
        '${repo['uncommitted_files_saved_after']} uncommitted file(s) saved afterwards',
    ];
    return parts.isEmpty ? 'newer work' : parts.join(' and ');
  }

  /// Where this project's cycle stands, kept apart from whether automation is
  /// enabled or autonomous.
  static String _cycleState({
    required bool active,
    required String continuation,
    required bool accepted,
  }) {
    if (active) return 'executing';
    return switch (continuation) {
      'goal_completed' => 'goal_completed',
      'awaiting_next_action' => 'preparing_successor',
      'awaiting_review_disposition' => 'waiting_for_review_disposition',
      'deferred_by_owner' => 'deferred_by_owner',
      'experiment_closed' => 'experiment_closed',
      'awaiting_review' => 'waiting_for_chatgpt_review',
      'waiting_for_owner' => 'waiting_for_owner_approval',
      'checking_approval' => 'checking_existing_approval',
      'ready' => 'ready_to_launch',
      'paused' => 'paused',
      'stopped' => 'stopped',
      'blocked' => 'blocked',
      _ => accepted ? 'completed' : 'idle',
    };
  }

  static String _stateHeadline(Map a) {
    return switch (a['continuation_state']) {
      'awaiting_review' => 'Completed; waiting for the independent review',
      'waiting_for_owner' => 'Waiting for the owner',
      'checking_approval' => 'Checking the existing owner approval; no owner action needed',
      'ready' => 'Authorized successor ready',
      'authorized_no_assignment' => 'Idle: no next assignment is planned',
      'paused' || 'stopped' => 'Automation ${a['continuation_state']}',
      'goal_completed' => 'Development goal completed',
      'deferred_by_owner' => 'Experiment deferred by the owner',
      'experiment_closed' => 'Experiment completed; candidate rejected and closed. Broader objective unresolved. Nothing running. No owner action required.',
      'awaiting_next_action' => 'Review completed; waiting for ChatGPT to publish the next action',
      'awaiting_review_disposition' => 'Review recorded; waiting for independent experiment/defect classification',
      'manual' => 'Idle: the owner starts each assignment',
      'blocked' when a['blocked_by'] == 'internal_error' => 'Blocked by an internal error: ${_clip('${a['why_not_running']}', 160)}',
      'blocked' => a['why_not_running'] == null ? 'Blocked' : 'Blocked: ${_clip('${a['why_not_running']}', 160)}',
      'no_executions' => 'Nothing has run yet',
      _ => 'Idle',
    };
  }

  /// A concise owner report built from [s] (the current state): what is
  /// running, the latest outcome as four separate facts, why nothing runs,
  /// the owner decisions and the risks. Posting it reports the observed
  /// state, never an earlier snapshot.
  static String ownerReport(Map<String, Object?> s) {
    final ex = s['execution'] as Map;
    final o = s['outcome'] as Map?;
    final a = s['automation'] as Map;
    final d = s['owner_decisions'] as Map;
    final eng = s['engineering'] as Map;
    final latest = ex['latest_completed'] as Map?;
    final active = ex['active'] as Map?;
    final improvement = eng['last_functional_improvement'] as Map?;
    final risks = (eng['outstanding_risks'] as List).cast<String>();
    return [
      '${s['project_name']}: ${s['headline']}.',
      if(s['experiment'] case final Map experiment)'Experiment ${experiment['id']}: ${experiment['phase']}; observed ${experiment['activity']}. Next: ${experiment['next_automatic_action']}. ${experiment['result']==null?'':jsonEncode(experiment['result'])} Experiment completion is not production acceptance.',
      if (active != null)
        '${active['lifecycle']=='queued'?'Queued (process not started)':active['lifecycle']=='running'?'Running':'Finalizing'}: ${active['id']}${active['objective'] == null ? '' : ' (${active['objective']})'}.',
      if (latest != null && o != null)
        'Latest: ${latest['id']} ${latest['outcome']}; review '
            '${o['review']=='reviewed'?'recorded':o['review']}; acceptance ${o['acceptance_met'] == true ? 'met' : 'not met'}; '
            '${o['functional_improvement'] == true ? 'application code improved' : 'no functional change (${o['change_scope'] ?? 'scope unknown'})'}.',
      if (active == null && a['why_not_running'] != null)
        'Why nothing runs: ${a['why_not_running']}.',
      '${a['operating_label']}; cycle: ${a['cycle_state']}.',
      if ((s['repository'] as Map?)?['newer_than_latest_execution'] == true)
        'Repository: ${describeExternal(s['repository'] as Map)} after the latest Bridge execution; completed outside the Bridge, not reviewed, not verified.',
      if (a['next'] != null) 'Next: ${a['next']}.',
      'Last functional improvement: '
          '${improvement == null ? 'none recorded' : '${improvement['execution_id']} (${improvement['finished_at']})'}.',
      if ((d['pending'] as int) > 0)
        'Owner decisions: ${d['pending']} pending '
            '(${(d['items'] as List).map((x) => (x as Map)['id']).join(', ')}); '
            '${d['independent_work_continues'] == true ? 'independent work continues' : 'the next step waits for them'}.',
      if (risks.isNotEmpty) 'Risks: ${risks.take(3).join('; ')}.',
    ].join('\n');
  }
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
