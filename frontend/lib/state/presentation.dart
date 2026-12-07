import '../data/models.dart';

String headline(String value) {
  final lines = value.trim().split('\n');
  return lines.firstWhere((x) => x.trim().isNotEmpty, orElse: () => value);
}

Json currentPostReview(Project? p, Automation? a, Review? r) =>
    r?.executionId == p?.latestResult?.id &&
        r?.raw['current_predecessor'] == true
    ? object(r?.raw['post_review'])
    : object(a?.raw['post_review']);
String projectStatus(Project? p, Automation? a, Review? r, bool connected) {
  if (p == null) return connected ? 'Ready' : 'Connecting';
  if (!connected) return 'Disconnected';
  if (p.active != null) {
    return switch (p.active!.state) {
      // Accepted but not started (2026-11-24): the owner's action, never "queued".
      'queued' when p.active!.held => 'Waiting for you',
      'queued' => 'Execution queued',
      'running' => 'Execution running',
      _ => 'Collecting final evidence',
    };
  }
  // The Bridge derives stopping points (decision/approval required, blocked, failed, paused/stopped, ended) once, from
  // persisted state, and publishes the same label in its events: show that label, not a second wording of our own.
  final stopped = stoppingPointLabel(p);
  if (stopped != null) return stopped;
  final control = p.automation;
  if (control == 'paused') return 'Paused';
  if (control == 'stopped') return 'Stopped';
  if (p.latestResult == null) return 'Ready';
  if (p.latestResult!.cancelled) return 'Cancelled';
  if (goalCompleted(p, a, r)) return 'Completed';
  final closure = currentPostReview(p, a, r);
  if (closure['state'] == 'experiment_closed') {
    return 'Experiment rejected; candidate closed';
  }
  if (closure['state'] == 'awaiting_review_disposition') {
    return 'Experiment finished; formal closure blocked';
  }
  if (a?.continuation['blocked_by'] == 'owner_judgment' &&
      objects(a?.continuation['pending_owner_decisions']).isEmpty) {
    return 'Blocked: review metadata';
  }
  if ([
    'assignment_approval',
    'protected_operation',
    'owner_judgment',
    'owner_recovery',
  ].contains(a?.continuation['blocked_by'])) {
    return 'Waiting for approval';
  }
  if (a?.continuation['blocked_by'] == 'review_disposition') {
    return 'Blocked: experiment verification';
  }
  final post = closure;
  if (post['state'] == 'blocked' && post['blocked_by'] == 'technical_blocker') {
    return 'Blocked: technical blocker';
  }
  if (text(a?.continuation['blocked_by']).isEmpty &&
      post['state'] == 'waiting_for_owner') {
    return 'Waiting for approval';
  }
  if (text(a?.continuation['blocked_by']).isNotEmpty ||
      a?.assignment?.state == 'planned' && a?.blocker.isNotEmpty == true) {
    return 'Blocked: evidence or continuation';
  }
  if (r == null || !['reviewed', 'needs_correction'].contains(r.status)) {
    return 'Reviewing';
  }
  if (a?.assignment?.state == 'planned') {
    return assignmentNeedsOwnerAction(a!)
        ? 'Waiting for approval'
        : continuationActionable(a.continuation) &&
              object(a.continuation['planned'])['eligible'] == true
        ? 'Assignment saved; awaiting automatic continuation'
        : 'Assignment saved; eligibility not yet verified';
  }
  return 'Awaiting next assignment';
}

String assignmentStatus(Assignment p, Automation a, Project? project) {
  final execution = project?.executions
      .where((e) => e.id == p.executionId)
      .firstOrNull;
  if (p.state == 'launched') {
    return execution?.state ?? 'Launch recorded; current state unavailable';
  }
  if (p.state != 'planned') return p.state;
  if (object(p.raw['approval'])['state'] == 'rejected') {
    return 'Owner rejected this assignment';
  }
  if (project?.active != null) return 'Proposed; execution state is refreshing';
  if (project?.latestResult?.id != p.predecessor) {
    return 'Proposed; predecessor state is refreshing';
  }
  if (a.continuation['authority'] == 'autonomous' &&
      project?.autonomous != true) {
    return 'Proposed; authorization needs refresh';
  }
  final c = a.continuation, planned = object(c['planned']);
  if (planned['proposal_id'] != p.id || c['predecessor'] != p.predecessor) {
    return 'Proposed; eligibility not verified';
  }
  if (project?.automation == 'paused') return 'Proposed; automation is paused';
  if (project?.automation == 'stopped') {
    return 'Proposed; automation is stopped';
  }
  if (assignmentNeedsOwnerAction(a)) return 'Awaiting explicit owner approval';
  if (a.blocker.isNotEmpty) {
    return c['blocked_by'] == 'review_disposition'
        ? 'Saved; blocked by experiment verification'
        : 'Saved; blocked';
  }
  return continuationActionable(c) && planned['eligible'] == true
      ? 'Saved; awaiting automatic continuation'
      : 'Saved; eligibility not yet verified';
}

// The policy's action ownership is authoritative; a pending storage field
// alone does not mean the owner must approve an autonomous assignment.
bool assignmentNeedsOwnerAction(Automation a) {
  final code = text(a.continuation['blocked_by']);
  if ([
    'assignment_approval',
    'protected_operation',
    'owner_recovery',
  ].contains(code)) {
    return true;
  }
  // The Bridge computes this from the project's authority and the saved approval. Another launch blocker (a review
  // disposition, missing evidence, eligibility) does not remove an approval the owner still owes.
  return object(a.continuation['planned'])['needs_user_confirmation'] == true;
}

String resultMeaning(Review r) => r.rejectedExperiment
    ? 'The experiment was valid, but the candidate did not meet its adoption criteria. Improvement was not demonstrated.'
    : r.status == 'needs_correction'
    ? 'The recorded defects need correction. Application improvement has not been established.'
    : r.accepted == true
    ? 'The engineering criteria were accepted. Application quality improvement is not separately recorded.'
    : 'An accepted application improvement has not been established.';
String reviewSummary(Review r) => r.rejectedExperiment
    ? 'The investigation was valid; the candidate was rejected.'
    : r.status == 'needs_correction'
    ? 'The independent reviewer found work that needs correction.'
    : r.accepted == true
    ? 'The independent reviewer accepted this engineering milestone.'
    : r.accepted == false
    ? 'The independent reviewer did not accept the work.'
    : 'Independent review is still pending.';
// Plain-language wording only. The raw server blocker (which may name
// decisions, commands or paths) stays in Technical details: see [technicalBlocker].
String technicalBlocker(Automation a) {
  final code = text(a.continuation['blocked_by']);
  final raw = a.blocker;
  return [
    if (code.isNotEmpty) 'Blocked by: $code',
    if (raw.isNotEmpty) 'Recorded blocker: $raw',
  ].join('\n');
}

String blockerMessage(Automation a) => switch (text(
  a.continuation['blocked_by'],
)) {
  'review_disposition' =>
    'The next assignment is saved, but experiment verification needs reconciliation with the independent review. ${object(a.continuation['planned'])['needs_user_confirmation'] == false ? 'No additional owner approval is required.' : 'Verification reconciliation is separate from assignment approval.'}',
  'review' => 'The next assignment is saved and awaits independent review.',
  'evidence_conflict' =>
    'The next assignment is saved, but its evidence needs reconciliation.${text(a.continuation['evidence_conflict']).isEmpty ? '' : ' ${text(a.continuation['evidence_conflict'])}'}',
  'proposal_rejected' =>
    'The owner rejected this exact assignment. It will not launch.',
  'protected_operation' =>
    'An operation outside the approved routine scope needs your explicit approval.',
  'assignment_approval' => 'The proposed assignment needs owner approval.',
  'owner_judgment' =>
    objects(a.continuation['pending_owner_decisions']).isEmpty
        ? 'The review holds continuation, but no actionable owner decision is recorded. The reviewer must reconcile this metadata; there is nothing for you to approve.'
        : 'An owner decision must be resolved before this assignment can proceed.',
  'owner_recovery' =>
    'Cancelled work needs explicit owner authorization before recovery.',
  _ =>
    a.blocker.isEmpty
        ? 'No recorded reason is available; refresh the current state.'
        : 'The Bridge recorded a reason this assignment is not launching. It is listed under Technical details.',
};
const routineScope =
    'Ordinary application and test code, tests and analyzers, bounded local evaluations, documented corrections and eligible next milestones within this objective. All listed protected operations are excluded.';
String developmentText(Json effort, [String suggested = '']) =>
    effort['objective'] != null || effort['scope'] != null
    ? '## Development objective\n${text(effort['objective'])}\n\n## Allowed routine operations\n${text(effort['scope'])}'
    : suggested;
Json mapDevelopment(String value, Json effort) {
  var objective = value.trim();
  final scope = text(effort['scope'], routineScope),
      lines = objective.replaceAll('\r\n', '\n').split('\n');
  const oh = '## Development objective', sh = '## Allowed routine operations';
  if (lines.contains(oh) || lines.contains(sh)) {
    if (lines.where((x) => x == oh).length != 1 ||
        lines.where((x) => x == sh).length != 1 ||
        lines.first != oh ||
        lines.indexOf(sh) < 2) {
      throw const FormatException(
        'Clarify the saved objective and operation sections. Current authority is unchanged.',
      );
    }
    final at = lines.indexOf(sh);
    objective = lines.sublist(1, at).join('\n').trim();
    if (lines.sublist(at + 1).join('\n').trim() !=
        scope.replaceAll('\r\n', '\n').trim()) {
      throw const FormatException(
        'These instructions change the saved permissions. Use the existing owner-decision workflow; current authority is unchanged.',
      );
    }
  }
  if (objective.length < 5) {
    throw const FormatException('Describe the development effort.');
  }
  return {'objective': objective, 'scope': scope};
}

String executionMeaning(Execution e) => switch (e.state) {
  'completed' => 'Completed',
  'cancelled' => 'Cancelled; recovery needs explicit owner authorization',
  'failed' => 'Failed; read the recorded evidence',
  'queued' => 'Queued',
  'running' => 'Running',
  'finalizing' => 'Collecting final evidence',
  _ => e.state,
};
String historyMeaning(Execution e) {
  if (e.cancelled) return 'Cancelled';
  if (e.active) return executionMeaning(e);
  final state = executionMeaning(e);
  return e.review == 'needs_correction'
      ? '$state · Needs correction'
      : e.raw['engineering_outcome'] == 'valid_rejected_experiment'
      ? '$state · Valid experiment; candidate rejected'
      : e.review == 'reviewed'
      ? e.raw['acceptance_met'] == true
            ? '$state · Accepted'
            : '$state · Not accepted'
      : e.state == 'completed'
      ? 'Completed · Awaiting independent review'
      : state;
}

bool goalCompleted(Project? p, Automation? a, Review? r) {
  final id = p?.latestResult?.id;
  if (id == null || p?.active != null) return false;
  final post = object(a?.raw['post_review']),
      reviewPost = object(r?.raw['post_review']);
  return post['state'] == 'goal_completed' && post['execution_id'] == id ||
      a?.continuation['blocked_by'] == 'goal_completed' &&
          a?.continuation['predecessor'] == id ||
      r?.executionId == id &&
          reviewPost['state'] == 'goal_completed' &&
          reviewPost['execution_id'] == id;
}

String historyStatus(Execution e, Project p, Automation? a) {
  final base = historyMeaning(e),
      control = object(p.raw['control']),
      active = object(control['current_execution']);
  if (active['id'] == e.id && text(active['held_reason']).isNotEmpty) {
    return '$base · Blocked';
  }
  if (a?.project == p.id &&
      a?.continuation['predecessor'] == e.id &&
      [
        'protected_operation',
        'assignment_approval',
        'owner_judgment',
        'owner_recovery',
      ].contains(a?.continuation['blocked_by'])) {
    return '$base · Waiting for owner action';
  }
  return base;
}


/// Whether the continuation says a successor can launch now. Authority alone (`authority_permits`, the older
/// `authorized`) is not readiness: a proposal must exist and nothing may block it. Older servers send only
/// `authorized`; then the proposal's own `eligible` flag (checked by the callers) is the second condition.
bool continuationActionable(Json c) =>
    c.containsKey('actionable') ? c['actionable'] == true : c['authorized'] == true;


/// The label of the most urgent current stopping point the Bridge reports for [p] (null when it reports none, or from an
/// older Bridge that does not). Priority: a failure that cannot continue, a blocker, a required decision, an ending,
/// then paused/stopped automation.
String? stoppingPointLabel(Project p) {
  final points = objects(object(p.raw['automation'])['stopping_points']);
  if (points.isEmpty) return null;
  const order = ['work.failed', 'work.blocked', 'owner.decision_required', 'work.ended', 'automation.stopped'];
  final ranked = [...points]
    ..sort((a, b) {
      final x = order.indexOf(text(a['name'])), y = order.indexOf(text(b['name']));
      return (x < 0 ? order.length : x).compareTo(y < 0 ? order.length : y);
    });
  final label = text(ranked.first['label']);
  return label.isEmpty ? null : label;
}
