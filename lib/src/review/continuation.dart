import 'lineage.dart';
import '../state_file.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import 'automation.dart';
import 'autonomy.dart';
import 'batch.dart';
import 'bridge_constants.dart';
import 'completion.dart';
import 'owner_authorizations.dart';

/// The one decision about what may follow a project's latest finished
/// execution. Every answer about continuation reads it:
/// - get_pending_handoff (its action and `continuation`);
/// - run_claude_task (the launch check, through [ContinuationPolicy.launchBlock]);
/// - propose_next_assignment (the proposal's real eligibility);
/// - get_automation_status, get_execution_summary and resume_automation;
/// - the monitor's delivery stages.
///
/// So no tool can report "enabled" or "accepted" while another refuses the
/// launch for a reason the first never mentioned.
///
/// It keeps apart five independent facts, each from its own durable record:
/// - the execution outcome (the execution);
/// - the review outcome (the completion record);
/// - the automation control (pause / stop);
/// - the authorization (a batch, persistent autonomy, an owner recovery
///   after a cancellation, or the user for each assignment);
/// - the continuation itself (a proposal, the successor).
///
/// Nothing here writes, and nothing is cached, so the same records always
/// give the same answer, before and after a restart.
class ContinuationPolicy {
  ContinuationPolicy(
    this.manager, {
    this.automation,
    this.batches,
    this.autonomy,
    required this.recordOf,
  });

  final ExecutionManager manager;
  final AutomationControl? automation;
  final BatchStore? batches;
  final AutonomyControl? autonomy;
  final Map<String, Object?>? Function(Execution e) recordOf;

  /// Why a successor of [follows] may not start now under the project's
  /// authority, or null. The checks shared by every consumer: the owner's
  /// pause or stop, then the approved batch, then persistent autonomy
  /// (including an owner recovery after a cancellation). [persist] lets a
  /// real launch record a batch's end; status reads never write.
  ({String authority, ContinuationBlock? block}) launchBlock(
    String projectId, {
    required String? follows,
    String kind = 'next',
    bool protectedExcluded = true,
    bool persist = false,
    AssignmentScope? scope,
  }) {
    final control = automation?.blocker(projectId);
    final batch = batches?.active(projectId);
    final authority = batch != null
        ? 'batch'
        : (autonomy?.enabled(projectId) ?? false)
        ? 'autonomous'
        : 'manual';
    if (control != null) {
      return (
        authority: authority,
        block: ContinuationBlock('owner_control', control),
      );
    }
    // Damaged durable state is not absent state: a batch that cannot be read would drop its limits, and a
    // predecessor record that cannot be read would look unreviewed. Launch waits until the file is restored.
    final batchFault = batches?.fault(projectId);
    if (batchFault != null) {
      return (
        authority: authority,
        block: ContinuationBlock(
          'state_unreadable',
          'The batch record is ${batchFault.kind} (${batchFault.detail}); nothing launches until it is restored. The damaged file was preserved.',
        ),
      );
    }
    final corruptExec = manager.corruptRecordFault();
    if (corruptExec != null) {
      return (
        authority: authority,
        block: ContinuationBlock('state_unreadable', corruptExec),
      );
    }
    final predecessorFault = follows == null
        ? null
        : faultOf(
            manager.get(follows) == null
                ? null
                : recordOf(manager.get(follows)!),
          );
    if (predecessorFault != null) {
      return (
        authority: authority,
        block: ContinuationBlock(
          'state_unreadable',
          'The completion record of $follows is ${predecessorFault['kind']} (${predecessorFault['detail']}); nothing launches until it is restored. The damaged file was preserved.',
        ),
      );
    }
    // The same owner-authorization check for every authority: a batch, a
    // manual assignment or persistent autonomy never bypasses a pending
    // decision the work depends on or a protected operation.
    if (scope != null) {
      final scoped = autonomy?.scopeBlock(
        projectId,
        scope.at(follows: follows, kind: kind),
      );
      if (scoped != null) return (authority: authority, block: scoped);
    }
    final predecessor = follows == null ? null : manager.get(follows);
    final terminal = predecessor == null
        ? null
        : autonomy?.postReviewBlock(
            projectId,
            predecessor,
            promptSha: scope?.promptSha,
          );
    if (terminal != null) return (authority: authority, block: terminal);
    if (batch != null) {
      final b = persist ? batches!.blocker(batch) : batches!.peekBlocker(batch);
      final planned = automation?.read(projectId)['planned'] as Map?;
      final isApprovedPostBatch =
          (batch.status == 'complete' ||
              batch.cycles.length >= batch.maxCycles) &&
          planned?['status'] == 'planned' &&
          planned?['follows_execution_id'] == follows &&
          (planned?['approval'] as Map?)?['state'] == 'approved';
      if (!isApprovedPostBatch) {
        return (
          authority: authority,
          block: b == null ? null : ContinuationBlock('batch', b),
        );
      }
    }
    if (authority == 'autonomous') {
      return (
        authority: authority,
        block: autonomy!.check(
          projectId,
          follows,
          kind: kind,
          protectedExcluded: protectedExcluded,
          scope: scope,
        ),
      );
    }
    return (
      authority: authority,
      block: follows == null
          ? null
          : autonomy?.reviewBlock(
              projectId,
              follows,
              kind: kind,
              protectedExcluded: protectedExcluded,
              scope: scope,
            ),
    );
  }

  /// The continuation of [projectId]'s latest finished execution, or null
  /// when nothing has finished yet.
  Continuation? evaluate(String projectId) {
    final latest = autonomy?.head(projectId) ?? lineageHead(manager, projectId);
    if (latest == null) return null;
    final active = manager.activeFor(projectId);
    final successor = occupyingSuccessor(manager, latest);
    final record = recordOf(latest) ?? const {};
    final review = (record[BridgeKeys.review] as Map?) ?? const {};
    final reviewed =
        (review[BridgeKeys.status] == ReviewStatuses.reviewed ||
            review[BridgeKeys.status] == ReviewStatuses.needsCorrection) &&
        '${review[BridgeKeys.at]}'.compareTo(
              '${record['recorded_at'] ?? ''}',
            ) >=
            0;
    // The kind the autonomy rules use (an accepted review whose evidence
    // still shows failures continues with a correction).
    final kind =
        autonomy?.kindFor(latest) ??
        switch (review[BridgeKeys.status]) {
          ReviewStatuses.reviewed => ContinuationKinds.next,
          ReviewStatuses.needsCorrection => ContinuationKinds.correction,
          _ => null,
        };
    final control = automation?.read(projectId) ?? const {'state': 'enabled'};
    final savedPlan = (automation?.read(projectId)['planned'] as Map?);
    final effectiveKind =
        (savedPlan?['status'] == 'planned' &&
            savedPlan?['follows_execution_id'] == latest.id &&
            savedPlan?['continuation_kind'] is String &&
            (savedPlan?['is_redirection'] == true ||
                (savedPlan?['approval'] as Map?)?['state'] == 'approved'))
        ? savedPlan!['continuation_kind'] as String
        : (kind ?? 'next');
    final savedScope =
        savedPlan?['status'] == 'planned' &&
            savedPlan?['follows_execution_id'] == latest.id &&
            savedPlan?['scope'] is Map
        ? AssignmentScope.fromJson(
            savedPlan!['scope'],
            promptSha: savedPlan['sha256'] as String?,
          )
        : null;
    final launch = launchBlock(
      projectId,
      follows: latest.id,
      kind: effectiveKind,
      scope: savedScope,
    );
    ContinuationBlock? block;
    if (successor != null) {
      block = null;
    } else if (active != null) {
      final agentLabel = agentDisplayName(active.agent);
      block = active.lifecycle == 'queued'
          ? ContinuationBlock(
              'queued',
              '$agentLabel task ${active.id} is queued (process start not yet recorded)',
            )
          : active.lifecycle == 'finalizing'
          ? ContinuationBlock(
              'finalizing',
              'the Bridge is finalizing evidence for ${active.id}',
            )
          : ContinuationBlock(
              'running',
              '$agentLabel is still working on ${active.id}',
            );
    } else if (faultOf(record) != null) {
      block = ContinuationBlock(
        'state_unreadable',
        'The completion record of ${latest.id} is ${faultOf(record)!['kind']}; it is not "unreviewed". Restore the file (a copy of the damaged one is preserved) before any review or launch.',
      );
    } else if (!reviewed) {
      block = ContinuationBlock(
        'review',
        'the review of ${latest.id} is not recorded yet',
      );
    } else {
      block = launch.block;
    }
    final planned = (control['planned'] as Map?)?.cast<String, Object?>();
    final proposedAfter =
        planned != null &&
        planned['status'] == 'planned' &&
        latest.finishedAt != null &&
        '${planned['at']}'.compareTo(latest.finishedAt!.toIso8601String()) >=
            0 &&
        (planned['proposal_id'] == null ||
            planned['follows_execution_id'] == latest.id);
    // The planned assignment is judged by what it declares (its protected
    // operations, owner authorization and decision dependencies): exactly
    // the check run_claude_task applies to it.
    ContinuationBlock? plannedBlock = block;
    if (proposedAfter && block == null && successor == null) {
      plannedBlock = launchBlock(
        projectId,
        follows: latest.id,
        kind: (planned['continuation_kind'] as String?) ?? kind ?? 'next',
        protectedExcluded:
            planned['proposal_id'] == null ||
            planned['protected_operations_excluded'] == true,
        scope: AssignmentScope.fromJson(
          planned['scope'] ?? const {},
          promptSha: planned['sha256'] as String?,
        ),
      ).block;
    }
    // A proposal naming a decision-scoped owner approval it is not yet linked to is not an owner question by itself: the
    // reconciler verifies it against the decision and links it. Only a verified scope difference asks the owner, and
    // then with that difference and the decision to make.
    if (plannedBlock?.code == 'protected_operation' && planned != null && proposedAfter) {
      final unrefined = plannedBlock;
      final b = autonomy?.decisions?.decisionBindingStatus(projectId, planned.cast<String, Object?>()) ?? const {};
      switch (b['state']) {
        case 'reconcilable':
          plannedBlock = ContinuationBlock(
            'approval_check',
            'checking the existing owner approval: this ${planned['continuation_kind']} ${b['correction_of'] == null ? 'follows the decision\'s review' : 'corrects ${b['correction_of']}, which ran under that approval'} and verifies within decision ${b['decision_id']} (authorization ${b['authorization_id']}); the Bridge links it to this exact proposal and starts it when every other gate passes. No owner action is needed',
          );
        case 'excess':
          plannedBlock = ContinuationBlock(
            'protected_operation',
            'this proposal goes beyond the approval recorded in decision ${b['decision_id']}: ${b['difference']}. Owner decision needed: ${b['owner_decision']}. (${b['reason']})',
          );
        case 'unverifiable':
          plannedBlock = ContinuationBlock(
            'approval_check_failed',
            'the Bridge could not verify this proposal against the existing approval in decision ${b['decision_id']}: ${b['reason']} The proposing reviewer republishes a current proposal; the owner has nothing to decide',
          );
        case 'error':
          plannedBlock = ContinuationBlock(
            'internal_error',
            'internal error while checking the existing approval in decision ${b['decision_id']}: ${b['reason']}',
          );
      }
      // The launch check of the saved scope is the same check: it reads as what the binding status found.
      if (!identical(plannedBlock, unrefined) && identical(block, unrefined)) block = plannedBlock;
    }
    if (proposedAfter &&
        successor == null &&
        plannedBlock == null &&
        planned['proposal_id'] != null) {
      final project = manager.config.project(projectId);
      final expectedAgent =
          (planned[BridgeKeys.agent] as String?) ?? AgentIds.claude;
      final currentResolved = project == null
          ? null
          : manager.agents.resolve(
              project,
              agentOverride: planned['agent_override'] as String?,
              modelOverride: planned['model_override'] as String?,
              effortOverride: planned['effort_override'] as String?,
            );
      if (currentResolved != null &&
          (currentResolved.agent != expectedAgent ||
              currentResolved.model != planned[BridgeKeys.model] ||
              currentResolved.effort != planned[BridgeKeys.effort])) {
        plannedBlock = ContinuationBlock(
          'stale_proposal',
          'The proposed assignment agent, model or effort changed since this proposal was saved; inspect and republish.',
        );
      } else if (planned['review_evidence_identity'] != null &&
          !reviewEvidenceMatches(
            latest,
            record,
            planned['review_evidence_identity'],
          )) {
        plannedBlock = ContinuationBlock(
          'stale_proposal',
          'The predecessor review or its verified evidence changed since this proposal was saved; inspect and republish.',
        );
      } else if (planned['continuation_mode'] == 'autonomous' &&
          launch.authority == 'autonomous' &&
          planned['development_effort_id'] !=
              (autonomy?.read(projectId)['development_effort']
                  as Map?)?['id']) {
        plannedBlock = ContinuationBlock(
          'effort_scope',
          'The development effort changed; publish a fresh proposal within its current scope.',
        );
      } else if (planned['review_at'] != review['at'] ||
          (planned['continuation_kind'] != kind &&
              planned['is_redirection'] != true)) {
        plannedBlock = ContinuationBlock(
          'stale_proposal',
          'the review changed; prepare a new proposal',
        );
      } else if ((planned['approval'] as Map?)?['state'] == 'rejected') {
        plannedBlock = ContinuationBlock(
          'proposal_rejected',
          'the owner rejected this exact assignment',
        );
      } else if ((launch.authority == 'manual' ||
              planned['continuation_mode'] == 'owner_approved') &&
          (planned['approval'] as Map?)?['state'] != 'approved') {
        plannedBlock = ContinuationBlock(
          'assignment_approval',
          'the owner must approve or reject the exact proposed assignment',
        );
      }
    }
    return Continuation._(
      predecessor: latest,
      successor: successor,
      kind: kind,
      authority: launch.authority,
      block: block,
      automationControl: '${control['state']}',
      review: review.cast<String, Object?>(),
      recordOfPredecessor: record,
      reviewed: reviewed,
      recovery: latest.state == ExecutionState.cancelled
          ? autonomy?.recoveries.forExecution(latest)
          : null,
      planned: proposedAfter ? planned : null,
      plannedBlock: plannedBlock,
      evidenceConflict: autonomy?.evidenceConflict(latest),
      pendingDecisions: autonomy?.decisions?.open(projectId) ?? const [],
      authorizations: autonomy?.authorizations.active(projectId) ?? const [],
    );
  }
}

/// [ContinuationPolicy.evaluate]'s answer for one predecessor.
class Continuation {
  Continuation._({
    required this.predecessor,
    required this.successor,
    required this.kind,
    required this.authority,
    required this.block,
    required this.automationControl,
    required this.review,
    required this.recordOfPredecessor,
    required this.reviewed,
    required this.recovery,
    required this.planned,
    this.plannedBlock,
    this.evidenceConflict,
    this.pendingDecisions = const [],
    this.authorizations = const [],
  });

  final Execution predecessor;
  final Execution? successor;

  /// "next" after an accepted review, "correction" after needs_correction.
  final String? kind;

  /// What authorizes a successor: "batch", "autonomous" or "manual" (the
  /// user confirms each assignment in ChatGPT).
  final String authority;
  final ContinuationBlock? block;
  final String automationControl;
  final Map<String, Object?> review;
  final Map<String, Object?> recordOfPredecessor;
  final bool reviewed;

  /// The owner's recovery authorization after a cancellation, evaluated.
  final Map<String, Object?>? recovery;

  /// The proposal recorded after the predecessor finished, if any.
  final Map<String, Object?>? planned;

  /// Why the planned assignment, as declared, may not start.
  final ContinuationBlock? plannedBlock;

  /// Unresolved owner decisions of the project: each blocks only the
  /// operations that depend on it, never independent work.
  final List<Map<String, Object?>> pendingDecisions;

  /// The owner's authorizations in force.
  final List<Map<String, Object?>> authorizations;

  /// An accepted review the verified evidence contradicts (still failing
  /// tests): continued by a correction, never by the owner.
  final String? evidenceConflict;

  /// A successor may start now without asking the user again.
  bool get authorized =>
      successor == null &&
      block == null &&
      plannedBlock == null &&
      (authority != 'manual' ||
          (planned?['approval'] as Map?)?['state'] == 'approved');

  /// The one successor's launch is not refused by any Bridge gate (a
  /// manual launch still needs the user's confirmation in ChatGPT).
  bool get eligible => successor == null && block == null;

  String? get blockedBecause =>
      successor != null || authorized
      ? null
      : block?.reason ??
            plannedBlock?.reason ??
            (authority == 'manual'
                ? 'no approved batch or persistent autonomous development: '
                      'the user authorizes the next assignment'
                : null);

  /// Who must act to clear the blocker that currently stops the successor, or null when nothing blocks it.
  String? get blockedActor => successor != null
      ? null
      : blockerActor((block ?? plannedBlock)?.code);

  String get executionOutcome => predecessor.lifecycle;

  String get reviewOutcome => !reviewed
      ? 'not_reviewed'
      : review['user_decision_required'] == true
      ? 'user_decision_required'
      : review['status'] == 'needs_correction'
      ? 'needs_correction'
      : validRejectedExperiment(predecessor, recordOfPredecessor)
      ? 'valid_rejected_experiment'
      : review['acceptance_met'] == true
      ? 'accepted'
      : 'unclassified_review';

  /// What authority the next step needs.
  String get authorization => switch ((block ?? plannedBlock)?.code) {
    'assignment_approval' => 'per_assignment',
    'owner_recovery' => 'owner_recovery_required',
    'protected_operation' => 'protected_operation_requires_authorization',
    'owner_judgment' => 'owner_judgment_required',
    _ when (planned?['approval'] as Map?)?['state'] == 'approved' =>
      'exact_proposal_approved',
    _ when authority == 'manual' => 'per_assignment',
    _ when recovery != null => 'owner_recovery_authorized',
    _ => 'routine',
  };

  /// launched, ready (authorized and proposed), authorized, proposed (a
  /// manual proposal), not_proposed, or blocked.
  String get state => successor != null
      ? 'launched'
      : block != null
      ? 'blocked'
      : planned?['proposal_id'] != null && plannedBlock != null
      ? (plannedBlock!.code == 'assignment_approval' ? 'proposed' : 'blocked')
      : authorized && planned != null
      ? 'ready'
      : authority == 'manual'
      ? (planned == null ? 'not_proposed' : 'proposed')
      : planned == null
      ? 'authorized'
      : plannedBlock == null
      ? 'ready'
      : 'authorized';

  /// What can happen now, independent of what the authority would permit: `successor_<lifecycle>` once one exists,
  /// `blocked`, `nothing_proposed`, `proposal_blocked`, or `ready_to_launch`.
  String get actionableState => successor != null
      ? 'successor_${successor!.lifecycle}'
      : block != null
      ? 'blocked'
      : planned?['proposal_id'] == null
      ? 'nothing_proposed'
      : plannedBlock != null
      ? 'proposal_blocked'
      : authorized
      ? 'ready_to_launch'
      : 'awaiting_authority';

  Map<String, Object?> toJson() => {
    'predecessor': predecessor.id,
    'execution_outcome': executionOutcome,
    'review_outcome': reviewOutcome,
    'automation_control': automationControl,
    'authority': authority,
    'authorization': authorization,
    'state': state,
    'authorized': authorized,
    // Authority is one dimension, readiness another. `authority_permits` only says the standing authority would allow
    // an exact eligible successor; `actionable_state` says what can actually happen now. A proposal is not a queued
    // task and a queued task is not a running process, so each stage is reported separately.
    'authority_permits': authorized,
    'actionable': actionableState == 'ready_to_launch',
    'actionable_state': actionableState,
    'stages': {
      'proposal': planned == null
          ? 'none'
          : plannedBlock == null
          ? 'proposed'
          : 'proposed_blocked',
      'successor': successor == null ? 'none' : successor!.lifecycle,
    },
    'kind': authorized ? kind : null,
    'successor': successor?.id,
    'blocked_by': successor == null ? (block ?? plannedBlock)?.code : null,
    'affected_scope': successor == null
        ? blockerAffectedScope((block ?? plannedBlock)?.code)
        : null,
    'resolving_action': successor == null
        ? blockerResolvingAction(
            (block ?? plannedBlock)?.code,
            proposalId: planned?['proposal_id'] as String?,
            executionId: predecessor.id,
            authorizationId: (planned?['scope'] as Map?)?['owner_authorization_id'] as String?,
          )
        : null,
    'blocked_because': blockedBecause,
    'blocked_actor': blockedActor,
    'evidence_conflict': evidenceConflict,
    'recovery': recovery,
    // Blocked operations, kept apart from eligible work.
    'pending_owner_decisions': [
      for (final d in pendingDecisions)
        {
          'id': d['id'],
          'kind': d['kind'],
          'state': d['state'],
          'operation': d['operation'],
          'blocks': (d['blocks'] as List?)?.isNotEmpty == true
              ? d['blocks']
              : 'only assignments that declare a dependency on it '
                    '(depends_on_decisions); other work continues with its '
                    'operation excluded',
        },
    ],
    // Compact on purpose: the list grows with every authorization ever granted, and each scope is a long prose text. The
    // newest entries carry a clipped scope; the totals say exactly what is not shown. Every record stays unchanged on disk.
    ...compactAuthorizations(authorizations),
    'planned': planned == null
        ? null
        : {
            'proposal_id': planned!['proposal_id'],
            'approval': planned!['approval'],
            'follows_execution_id': planned!['follows_execution_id'],
            'status': planned!['status'],
            'at': planned!['at'],
            'sha256': planned!['sha256'],
            'objective': planned!['objective'],
            'eligible': successor == null && plannedBlock == null,
            'scope': planned!['scope'],
            'launch_blocked_because': successor != null
                ? '${predecessor.id} already has a successor (${successor!.id})'
                : plannedBlock?.reason,
            'needs_user_confirmation':
                authority != 'experiment' &&
                (authority == 'manual' ||
                    planned!['continuation_mode'] == 'owner_approved') &&
                (planned!['approval'] as Map?)?['state'] != 'approved',
          },
  };
}

/// The authorizations in force as compact response fields: the [shown] newest (by `granted_at`) with a scope clipped to
/// [scopeChars] characters (`scope_chars` is its full length), plus `owner_authorizations_total` and `_omitted` so nothing
/// is dropped silently. A read-only view of the records; it never changes or removes one.
Map<String, Object?> compactAuthorizations(List<Map<String, Object?>> all, {int shown = 8, int scopeChars = 160}) {
  final sorted = [...all]..sort((a, b) => '${b['granted_at']}'.compareTo('${a['granted_at']}'));
  return {
    'owner_authorizations': [
      for (final a in sorted.take(shown))
        {
          'id': a['id'],
          'operations': a['operations'],
          'scope': _clipScope(a['scope'], scopeChars),
          'scope_chars': '${a['scope'] ?? ''}'.length,
          'plan_sha256': a['plan_sha256'],
          'granted_at': a['granted_at'],
          'origin': (a['origin'] as Map?)?['channel'],
        },
    ],
    'owner_authorizations_total': all.length,
    'owner_authorizations_omitted': all.length > shown ? all.length - shown : 0,
  };
}

String? _clipScope(Object? scope, int max) {
  if (scope == null) return null;
  final t = '$scope';
  return t.length <= max ? t : '${t.substring(0, max)}… (clipped)';
}

/// The machine-readable launch blocker of a continuation's JSON: code, reason, who must act next and the resolving action.
/// Always present (with `blocked: false` and null fields when nothing blocks), so a caller never has to infer it from prose.
Map<String, Object?> launchBlockerOf(Map? continuation) {
  final code = continuation?['blocked_by'];
  final reason = continuation?['blocked_because'];
  final blocked = code != null || reason != null;
  return {
    'blocked': blocked,
    'code': code,
    'reason': reason,
    'next_actor': continuation?['blocked_actor'],
    'affected_scope': continuation?['affected_scope'],
    'resolving_action': continuation?['resolving_action'],
    if (continuation == null) 'note': 'No continuation is evaluated for this project yet (no finished execution).',
  };
}

/// The actor responsible for clearing a blocker, by its code. Shared by the continuation, the reconciler and the Monitor so
/// every surface names the same party.
String? blockerActor(String? code) => switch (code) {
  null => null,
  'assignment_approval' ||
  'owner_control' ||
  'owner_recovery' ||
  'owner_judgment' ||
  'protected_operation' ||
  'proposal_rejected' => 'owner',
  'effort_workspace' => 'owner',
  'stale_proposal' ||
  'effort_scope' => 'the proposing reviewer (publish a corrected proposal)',
  'review' || 'review_disposition' => 'the independent reviewer',
  'queued' =>
    'the Bridge (start the queued process or report a launch failure)',
  'finalizing' => 'the Bridge (finish evidence collection)',
  'running' => 'the active execution',
  'state_unreadable' => 'the operator (restore the damaged state file)',
  'evidence_not_finalized' =>
    'the Bridge (it finalizes retained evidence; reconcile_execution_evidence re-reads it)',
  'evidence_conflict' =>
    'the reviewer (launch one bounded correction of the verified failures)',
  'launch_refused' => 'the Bridge launch gate (see the refusal text)',
  'approval_check' => 'the Bridge (it links the existing owner approval to this exact proposal, then starts it)',
  'approval_check_failed' => 'the proposing reviewer (republish a current proposal; the approval itself stands)',
  'authority_link_obsolete' =>
    'the proposing reviewer (republish with release_owner_authorization_id; the owner has nothing to decide)',
  'internal_error' => 'the Bridge (an internal fault; it retries on its next pass)',
  _ => 'the Bridge (see blocked_because)',
};

/// Affected scope (`task`, `hypothesis`, `protected_operation` or `project`) for a blocker code.
String? blockerAffectedScope(String? code) => switch (code) {
  null => null,
  'protected_operation' => 'protected_operation',
  'owner_control' ||
  'effort_workspace' ||
  'state_unreadable' ||
  'batch' ||
  'goal_completed' => 'project',
  _ => 'task',
};

/// Concrete action that resolves a blocker code.
String? blockerResolvingAction(
  String? code, {
  String? proposalId,
  String? executionId,
  String? authorizationId,
}) => switch (code) {
  null => null,
  'assignment_approval' =>
    'Approve or reject proposal ${proposalId ?? 'in the Approval Center'} via submit_assignment_decision or the Monitor.',
  'protected_operation' =>
    'Grant explicit owner authorization via authorize_assignment or ./bridge decisions authorize, or exclude the protected operation.',
  'owner_judgment' =>
    'Record the owner decision in the Monitor Approval Center or via resolve_user_decision / submit_owner_decision.',
  'owner_recovery' =>
    'Authorize recovery after cancellation via authorize_cancelled_execution_recovery or approve an owner redirection proposal.',
  'owner_control' =>
    'Resume automation via ./bridge automation resume or the Monitor when ready.',
  'review' => 'Complete the independent review via set_review_status.',
  'review_disposition' =>
    'Record an evidence-backed review disposition (valid_rejected_experiment) via record_owner_report, or record needs_correction.',
  'evidence_not_finalized' =>
    'Run reconcile_execution_evidence or ./bridge review reconcile for ${executionId ?? 'the execution'}.',
  'evidence_conflict' =>
    'Reconcile or explain the evidence with reconcile_execution_evidence / explain_evidence, or launch a corrective cycle.',
  'authority_link_obsolete' =>
    'Republish the same proposal with propose_next_assignment, adding release_owner_authorization_id '
        '"${authorizationId ?? '<the linked authorization>'}" and no owner_authorization_id (routine work), or declare '
        'the protected work it performs in protected_operations.',
  'effort_workspace' =>
    'Owner: in the Monitor Settings re-record the development effort for the current project folder (choose a reviewed execution as its root), or point the project back at the folder the effort was authorized for. Publishing a new proposal does not clear this.',
  'stale_proposal' || 'effort_scope' || 'proposal_rejected' =>
    'Publish a fresh proposal with propose_next_assignment.',
  'queued' =>
    'Wait for the Bridge to spawn the queued process or report a concrete launch failure.',
  'running' =>
    'Wait for the active execution to finish or cancel it with stop_claude_task.',
  'finalizing' =>
    'Wait for the Bridge to finish collecting execution evidence.',
  _ => 'Resolve the reported blocker before launching the next task.',
};
