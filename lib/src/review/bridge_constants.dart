/// Shared field keys and state/action constants for Bridge execution, review,
/// continuation, and handoff records.
abstract final class BridgeKeys {
  static const String id = 'id';
  static const String kind = 'kind';
  static const String state = 'state';
  static const String status = 'status';
  static const String at = 'at';
  static const String reason = 'reason';
  static const String blockedBy = 'blocked_by';

  // Proposal & continuation fields
  static const String proposal = 'proposal';
  static const String continuation = 'continuation';
  static const String continuationKind = 'continuation_kind';
  static const String followsExecutionId = 'follows_execution_id';
  static const String predecessorReview = 'predecessor_review';
  static const String reviewAt = 'review_at';
  static const String workspace = 'workspace';
  static const String directory = 'directory';
  static const String agent = 'agent';
  static const String model = 'model';
  static const String requestedModel = 'requested_model';
  static const String reportedModel = 'reported_model';
  static const String effort = 'effort';
  static const String branch = 'branch';
  static const String agentDefaults = 'agent_defaults';
  static const String availableAgents = 'available_agents';

  // Authorization & evaluation fields
  static const String authorizations = 'authorizations';
  static const String evaluation = 'evaluation';
  static const String planSha256 = 'plan_sha256';
  static const String granted = 'granted';
  static const String grantedAt = 'granted_at';

  // Review & disposition fields
  static const String review = 'review';
  static const String acceptanceMet = 'acceptance_met';
  static const String architectureConcerns = 'architecture_concerns';
  static const String userDecisionRequired = 'user_decision_required';
  static const String openIssues = 'open_issues';
  static const String reviewDisposition = 'review_disposition';
  static const String outcome = 'outcome';

  // Verification & error fields
  static const String verification = 'verification';
  static const String evidenceFinalized = 'evidence_finalized';
  static const String checksPassed = 'checks_passed';
  static const String checksFailed = 'checks_failed';
  static const String checksUnknown = 'checks_unknown';
  static const String unresolvedChecksFailed = 'unresolved_checks_failed';
  static const String unresolvedChecksUnknown = 'unresolved_checks_unknown';
  static const String unresolvedNew = 'unresolved_new';
  static const String newRegressions = 'new_regressions';
  static const String errors = 'errors';
  static const String permissionDenials = 'PermissionDenials';
  static const String classification = 'classification';
  static const String needsUser = 'needs_user';
}

/// Continuation cycle kinds.
abstract final class ContinuationKinds {
  static const String next = 'next';
  static const String correction = 'correction';
}

/// Independent review statuses.
abstract final class ReviewStatuses {
  static const String notReviewed = 'not_reviewed';
  static const String reviewed = 'reviewed';
  static const String needsCorrection = 'needs_correction';
  static const String awaitingNextAction = 'awaiting_next_action';
  static const String waitingForOwner = 'waiting_for_owner';
}

/// Error item classifications in review reports.
abstract final class ErrorClassifications {
  static const String activeUnresolved = 'active_unresolved';
  static const String unverified = 'unverified';
  static const String explainedDiagnostic = 'explained_diagnostic';
  static const String correctedAndVerified = 'corrected_and_verified';
  static const String knownBaseline = 'known_baseline';
  static const String diagnosticCommandFailure = 'diagnostic_command_failure';
}

/// Handoff actions returned to ChatGPT and Monitor.
abstract final class HandoffActions {
  static const String reviewCompletedExecution = 'review_completed_execution';
  static const String startCorrectionCycle = 'start_correction_cycle';
  static const String startNextCycle = 'start_next_cycle';
  static const String proposeNext = 'propose_next';
  static const String needsUser = 'needs_user';
  static const String blocked = 'blocked';
  static const String none = 'none';
}

/// Supported and reserved execution agent identifiers and model reporting markers.
abstract final class AgentIds {
  static const String claude = 'claude';
  static const String agy = 'agy';
  static const String codex = 'codex';
  static const String unverifiedModel = 'unverified';

  static const List<String> supported = [claude, agy];
}

/// Returns the user-facing display name for an execution agent identifier.
String agentDisplayName(String? agentId) {
  if (agentId == null) return 'Agent';
  switch (agentId.trim().toLowerCase()) {
    case AgentIds.claude:
    case 'claude-code':
      return 'Claude Code';
    case AgentIds.agy:
    case 'antigravity':
      return 'Antigravity (AGY)';
    case AgentIds.codex:
      return 'Codex';
    case '':
      return 'Agent';
    default:
      return agentId.trim();
  }
}

/// Structured presentation of an agent's model, separating independently
/// verified models from unverified requested models.
class AgentModelDisplay {
  const AgentModelDisplay({
    required this.label,
    required this.value,
    required this.isVerified,
    this.note,
  });

  final String label;
  final String value;
  final bool isVerified;
  final String? note;
}

AgentModelDisplay formatAgentModel({
  String? requestedModel,
  String? reportedModel,
}) {
  final rep = reportedModel?.trim();
  final req = requestedModel?.trim();
  final isVerified =
      rep != null && rep.isNotEmpty && rep != AgentIds.unverifiedModel;
  if (isVerified) {
    return AgentModelDisplay(
      label: 'Model',
      value: rep,
      isVerified: true,
      note: 'Verified by agent stream',
    );
  }
  if (req != null && req.isNotEmpty) {
    return AgentModelDisplay(
      label: 'Requested model',
      value: req,
      isVerified: false,
      note: 'Not independently verified',
    );
  }
  return const AgentModelDisplay(
    label: 'Model',
    value: 'Model not recorded',
    isVerified: false,
    note: null,
  );
}
