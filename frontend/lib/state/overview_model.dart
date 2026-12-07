import '../data/models.dart';
import 'presentation.dart';

/// Presentation-only derivations for the Overview. Nothing here decides, authorizes or launches
/// anything; every value comes from recorded Bridge state and is absent when it is not recorded.
enum Tone { good, warn, bad, info, neutral }

enum RunKind { running, queued, finalizing, latest, none }

const _months = [
  'Jan',
  'Feb',
  'Mar',
  'Apr',
  'May',
  'Jun',
  'Jul',
  'Aug',
  'Sep',
  'Oct',
  'Nov',
  'Dec',
];

/// The viewer's local time, e.g. "Nov 2, 2026, 11:33 AM PST".
String formatLocal(DateTime at) {
  final t = at.toLocal();
  final h = t.hour % 12 == 0 ? 12 : t.hour % 12;
  return '${_months[t.month - 1]} ${t.day}, ${t.year}, $h:${t.minute.toString().padLeft(2, '0')} ${t.hour < 12 ? 'AM' : 'PM'} ${t.timeZoneName}';
}

String formatDuration(Duration d) {
  final s = d.inSeconds < 0 ? 0 : d.inSeconds;
  if (s >= 3600) return '${s ~/ 3600}h ${(s % 3600) ~/ 60}m ${s % 60}s';
  if (s >= 60) return '${s ~/ 60}m ${s % 60}s';
  return '${s}s';
}

String formatAge(Duration d) {
  final s = d.inSeconds;
  if (s < 5) return 'just now';
  if (s < 60) return '${s}s ago';
  if (s < 3600) return '${s ~/ 60}m ago';
  if (s < 86400) return '${s ~/ 3600}h ago';
  return '${s ~/ 86400}d ago';
}

/// One readable line from recorded prose: the first line, markup removed, cut at a sentence or word
/// boundary. The complete text stays available through the details pages.
String shortTitle(String raw, {int max = 140}) {
  final line = headline(raw)
      .trim()
      .replaceFirst(RegExp(r'^#+\s*'), '')
      .replaceFirst(
        RegExp(r'^(objective|task)\s*:\s*', caseSensitive: false),
        '',
      )
      .replaceAll(RegExp(r'\*\*|`'), '')
      .trim();
  if (line.length <= max) return line;
  final cut = line.substring(0, max);
  final stop = cut.lastIndexOf(RegExp(r'[.;] '));
  if (stop > max ~/ 2) return cut.substring(0, stop + 1);
  final space = cut.lastIndexOf(' ');
  return '${cut.substring(0, space > max ~/ 2 ? space : max)}…';
}

class TaskSummary {
  const TaskSummary({
    required this.kind,
    required this.title,
    required this.status,
    required this.tone,
    required this.review,
    required this.reviewTone,
    this.started,
    this.finished,
    this.frozenElapsed,
    this.activity,
    this.activityAt,
    this.step,
    this.inactivity,
    this.execution,
  });
  final RunKind kind;
  final String title, status, review;
  final Tone tone, reviewTone;
  final DateTime? started, finished, activityAt;
  final Duration? frozenElapsed;
  final String? activity, step, inactivity;
  final Execution? execution;
  bool get live =>
      kind == RunKind.running ||
      kind == RunKind.queued ||
      kind == RunKind.finalizing && frozenElapsed == null;
  String get heading => kind == RunKind.latest
      ? 'Latest task'
      : kind == RunKind.none
      ? 'Task'
      : 'Current task';
  String get durationLabel =>
      kind == RunKind.latest || frozenElapsed != null ? 'Duration' : 'Elapsed';
  Duration? get duration =>
      frozenElapsed ??
      (finished != null && started != null
          ? finished!.difference(started!)
          : null);
}

({String label, Tone tone}) reviewOf(Execution? e, Review? r) {
  if (e == null) return (label: 'Pending', tone: Tone.neutral);
  if (r != null && r.executionId == e.id) {
    if (r.rejectedExperiment) {
      return (label: 'Valid experiment; candidate rejected', tone: Tone.info);
    }
    if (r.status == 'needs_correction') {
      return (label: 'Needs correction', tone: Tone.warn);
    }
    if (r.accepted == true) return (label: 'Accepted', tone: Tone.good);
    if (r.accepted == false) return (label: 'Not accepted', tone: Tone.bad);
    return (label: 'Pending', tone: Tone.neutral);
  }
  if (e.review == 'needs_correction') {
    return (label: 'Needs correction', tone: Tone.warn);
  }
  if (e.review == 'reviewed') {
    return e.raw['acceptance_met'] == true
        ? (label: 'Accepted', tone: Tone.good)
        : (label: 'Not accepted', tone: Tone.bad);
  }
  return (label: 'Pending', tone: Tone.neutral);
}

TaskSummary taskSummary(Project? p, Json progress, Review? r) {
  final active = p?.active, shown = active ?? p?.latestResult;
  if (shown == null) {
    return const TaskSummary(
      kind: RunKind.none,
      title: 'No task has run yet',
      status: 'No task',
      tone: Tone.neutral,
      review: 'Pending',
      reviewTone: Tone.neutral,
    );
  }
  // Streamed progress belongs to one execution; it is used only for that execution.
  final mine = object(progress['execution'])['id'] == shown.id;
  final prog = mine ? object(progress['progress']) : <String, dynamic>{},
      act = mine ? object(progress['activity']) : <String, dynamic>{},
      time = object(prog['time']);
  final started = DateTime.tryParse(shown.startedAt ?? ''),
      finished = DateTime.tryParse(shown.finishedAt ?? '');
  String? activity;
  DateTime? at;
  final lastText = text(prog['last_progress']);
  if (lastText.isNotEmpty) {
    activity = shortTitle(lastText, max: 100);
    at = DateTime.tryParse(text(prog['last_progress_at']));
  } else if (text(act['title']).isNotEmpty) {
    activity = shortTitle(text(act['title']), max: 100);
    at = DateTime.tryParse(text(act['since']));
  }
  final step = text(
    prog['current_milestone'],
    text(object(progress['engineering'])['current_phase']),
  );
  final rv = reviewOf(shown, r);
  if (active != null) {
    final kind = switch (active.state) {
      'queued' => RunKind.queued,
      'running' => RunKind.running,
      _ => RunKind.finalizing,
    };
    // Once the process has ended the elapsed clock stops at the recorded end.
    final frozen =
        kind == RunKind.finalizing &&
            time['stopped'] == true &&
            time['elapsed_ms'] is num
        ? Duration(milliseconds: (time['elapsed_ms'] as num).toInt())
        : null;
    return TaskSummary(
      kind: kind,
      title: shortTitle(active.title),
      status: switch (kind) {
        RunKind.queued => 'Queued',
        RunKind.running => 'Running',
        _ => 'Collecting final evidence',
      },
      tone: kind == RunKind.queued ? Tone.neutral : Tone.info,
      review: 'Pending',
      reviewTone: Tone.neutral,
      started: started,
      frozenElapsed: frozen,
      activity: activity,
      activityAt: at,
      step: step.isEmpty ? null : step,
      inactivity: text(object(prog['inactivity'])['text']).isEmpty
          ? null
          : text(object(prog['inactivity'])['text']),
      execution: active,
    );
  }
  final (status, tone) = switch (shown.state) {
    'completed' => ('Completed', Tone.good),
    'failed' => ('Failed', Tone.bad),
    'cancelled' => ('Cancelled', Tone.warn),
    _ => (shown.state.isEmpty ? 'Finished' : shown.state, Tone.neutral),
  };
  return TaskSummary(
    kind: RunKind.latest,
    title: shortTitle(shown.title),
    status: status,
    tone: tone,
    review: rv.label,
    reviewTone: rv.tone,
    started: started,
    finished: finished,
    activity: activity,
    activityAt: at ?? finished,
    step: null,
    execution: shown,
  );
}

/// Holds that are the owner's to resolve, as opposed to technical failures.
const ownerBlockCodes = [
  'assignment_approval',
  'protected_operation',
  'owner_judgment',
  'owner_recovery',
];

enum NextLifecycle {
  unread,
  notProposed,
  awaitingDecision,
  blocked,
  authorized,
  queued,
  running,
  finalizing,
  complete,
}

enum NextAction { none, reviewProposal, viewApproved }

class NextStep {
  const NextStep({
    required this.lifecycle,
    required this.label,
    required this.tone,
    required this.explanation,
    this.objective = '',
    this.assignment,
    this.action = NextAction.none,
    this.ownerDecision = '',
    this.technical = '',
    this.technicalDetail = '',
    this.waitingForChatGpt = false,
    this.waitingSince,
    this.chatgptPrompt = '',
  });

  /// Only ChatGPT can take this step (it writes the next assignment) and it
  /// does not act on Bridge events by itself: when the wait began and the
  /// words the owner can send it.
  final bool waitingForChatGpt;
  final DateTime? waitingSince;
  final String chatgptPrompt;
  final NextLifecycle lifecycle;
  final String label,
      explanation,
      objective,
      ownerDecision,
      technical,
      technicalDetail;
  final Tone tone;
  final Assignment? assignment;
  final NextAction action;
}

/// The reviewer's blocker text can join an owner decision and a separate technical failure ("…
/// Additionally X failed: '…'"). They are different problems with different remedies, so they are shown apart.
({String owner, String technical, String raw}) splitBlocker(String reason) {
  final parts = reason.trim().split(RegExp(r'\s*\bAdditionally,?\s+'));
  final owner = parts.first.trim();
  if (parts.length < 2) return (owner: owner, technical: '', raw: '');
  final raw = parts.sublist(1).join(' ').trim();
  final quoted = RegExp(r"'([^']{8,})'").firstMatch(raw)?.group(1);
  return (
    owner: owner,
    technical: quoted != null
        ? 'The Bridge could not register the next assignment: $quoted'
        : 'A technical failure prevented the next assignment from being registered.',
    raw: raw,
  );
}

NextStep nextStep(
  Project? p,
  Automation? a,
  Review? r,
  List<OwnerDecision> decisions, {
  bool scopeCovered = false,
  String proposalNext = '',
  String readFailure = '',
  List<OwnerDecision> closed = const [],
}) {
  if (a == null && p != null) {
    // Nothing was read: "Not proposed" would claim the Bridge has no proposal. Say what is actually known.
    return NextStep(
      lifecycle: NextLifecycle.unread,
      label: readFailure.isEmpty ? 'Reading' : 'Not refreshed',
      tone: readFailure.isEmpty ? Tone.neutral : Tone.bad,
      explanation: readFailure.isEmpty
          ? 'The saved assignment state has not been read yet.'
          : 'The saved assignment state could not be read, so any pending proposal is not shown. Retry the refresh.',
    );
  }
  final active = p?.active, post = currentPostReview(p, a, r);
  final recorded = a?.assignment;
  if (active != null) {
    if (active.state == 'queued') {
      return const NextStep(
        lifecycle: NextLifecycle.queued,
        label: 'Queued',
        tone: Tone.neutral,
        explanation:
            'The assignment is queued. No process start is recorded yet.',
      );
    }
    if (active.state == 'running') {
      return const NextStep(
        lifecycle: NextLifecycle.running,
        label: 'Running',
        tone: Tone.info,
        explanation: 'This assignment has started and is shown above. Its independent review decides what follows.',
      );
    }
    return const NextStep(
      lifecycle: NextLifecycle.finalizing,
      label: 'Finishing',
      tone: Tone.info,
      explanation: 'The execution has finished. The Bridge is verifying the evidence; the next step follows independent review.',
    );
  }
  if (goalCompleted(p, a, r)) {
    return const NextStep(
      lifecycle: NextLifecycle.complete,
      label: 'Complete',
      tone: Tone.good,
      explanation: 'The reviewer recorded the development objective as complete. No next assignment is required.',
    );
  }
  if (post['state'] == 'experiment_closed') {
    // An experiment that ran and failed its criteria, formally closed: nothing is queued and nothing awaits the
    // owner; the broader objective is not resolved by this.
    return const NextStep(
      lifecycle: NextLifecycle.complete,
      label: 'Experiment closed',
      tone: Tone.neutral,
      explanation:
          'Experiment completed; candidate rejected and closed. Broader objective unresolved. Nothing running. No owner action required. The independent review rejected the candidate and acceptance stays false; new work needs a different, evidence-backed proposal.',
    );
  }
  // A saved proposal that still needs the owner's approval is shown with its controls even while closure is blocked: the
  // approval is saved apart from the launch gate, and the blocker stays listed beside it.
  final owesApproval = recorded?.state == 'planned' && a != null && assignmentNeedsOwnerAction(a);
  if (post['state'] == 'awaiting_review_disposition' && !owesApproval) {
    // A saved next proposal does not hide that closure is blocked; it is stated alongside.
    final approvedSaved = recorded?.state == 'planned' &&
        object(recorded!.raw['approval'])['state'] == 'approved';
    final saved = recorded?.state == 'planned'
        ? approvedSaved
              ? ' Your approval of the next proposal is saved and unchanged; it has not started and will launch only once every gate passes.'
              : ' A next proposal is saved and unchanged; saved is not approved and not started.'
        : '';
    final diagnostic = object(post['diagnostic']);
    final missing = (diagnostic['missing'] is List
            ? diagnostic['missing'] as List
            : const [])
        .map((x) => '$x')
        .join('\n');
    final repair = (diagnostic['resolve_with'] is List
            ? diagnostic['resolve_with'] as List
            : const [])
        .map((x) => '$x')
        .join('\n');
    return NextStep(
      lifecycle: NextLifecycle.blocked,
      label: 'Closure blocked',
      tone: Tone.bad,
      technical: missing.isNotEmpty ? missing : text(post['reason']),
      technicalDetail: repair,
      assignment: recorded?.state == 'planned' ? recorded : null,
      objective: approvedSaved ? shortTitle(recorded.objective) : '',
      action: approvedSaved ? NextAction.viewApproved : NextAction.none,
      explanation:
          'The experiment finished and the independent review is recorded (acceptance not met). Formal classification is blocked technically by the Bridge, not by the review or a decision of yours: no owner action is required. Nothing is running and no successor is queued.$saved${repair.isEmpty ? '' : ' Repair: $repair'}',
    );
  }
  final planned = recorded?.state == 'planned' ? recorded : null;
  final waiting = post['state'] == 'waiting_for_owner';
  final split = waiting
      ? splitBlocker(text(post['reason']))
      : (owner: '', technical: '', raw: '');
  final decisionTitle = decisions.isEmpty
      ? ''
      : decisions.map((d) => d.title).join('; ');
  if (planned != null && a != null) {
    final needs = assignmentNeedsOwnerAction(a),
        approved = object(planned.raw['approval'])['state'] == 'approved';
    // A registered assignment is current durable state: an earlier registration
    // failure in the review text is history, not a blocker. A hold that is an
    // owner decision is shown as that decision, never as a technical failure.
    final code = text(a.continuation['blocked_by']);
    final technicalHold =
        a.blocker.isNotEmpty && !ownerBlockCodes.contains(code);
    final technical = technicalHold ? blockerMessage(a) : '';
    final detail = technicalHold ? technicalBlocker(a) : '';
    final ownerHold =
        decisions.isEmpty && ownerBlockCodes.contains(code) && !needs
        ? blockerMessage(a)
        : '';
    if (needs) {
      return NextStep(
        lifecycle: NextLifecycle.awaitingDecision,
        label: 'Awaiting decision',
        tone: Tone.warn,
        assignment: planned,
        objective: shortTitle(planned.objective),
        technical: technical,
        technicalDetail: detail,
        action: approved ? NextAction.viewApproved : NextAction.reviewProposal,
        explanation: approved
            ? 'Assignment approval is saved. Any remaining launch blocker is shown below; no repeat approval is required.'
            : scopeCovered &&
                  (object(planned.raw['scope'])['protected_operations']
                              as List? ??
                          const [])
                      .isNotEmpty
            ? 'Protected-operation permission for this exact assignment is saved. One step remains: approve starting it.'
            : proposalNext.isNotEmpty
            ? proposalNext
            : 'This exact assignment awaits owner approval. Any protected scope must be authorized for this assignment; earlier approvals do not transfer.',
      );
    }
    if (decisions.isEmpty && (code == 'approval_check' || code == 'internal_error')) {
      // Neither is a question for the owner: the Bridge is linking the existing approval, or failed to and retries.
      final checking = code == 'approval_check';
      return NextStep(
        lifecycle: checking ? NextLifecycle.authorized : NextLifecycle.blocked,
        label: checking ? 'Checking existing approval' : 'Blocked by an internal error',
        tone: checking ? Tone.info : Tone.bad,
        assignment: planned,
        objective: shortTitle(planned.objective),
        technical: checking ? '' : blockerMessage(a),
        technicalDetail: checking ? '' : technicalBlocker(a),
        action: approved ? NextAction.viewApproved : NextAction.none,
        explanation: checking
            ? 'Your existing approval covers this work. The Bridge is linking it to this exact proposal and starts it as soon as every other check passes. No action is needed from you.'
            : 'The Bridge hit an internal error while checking the existing approval. This is not a decision for you; the Bridge retries on its own.',
      );
    }
    if (a.blocker.isNotEmpty || decisions.isNotEmpty) {
      // An owner-judgment hold with no open decision is a blocker, not a question for the owner.
      final noDecisionHold = decisions.isEmpty && code == 'owner_judgment' && ownerHold.isNotEmpty;
      final awaiting = decisions.isNotEmpty || (ownerHold.isNotEmpty && !noDecisionHold);
      return NextStep(
        lifecycle: awaiting
            ? NextLifecycle.awaitingDecision
            : NextLifecycle.blocked,
        label: awaiting ? 'Awaiting decision' : 'Blocked',
        tone: awaiting ? Tone.warn : Tone.bad,
        assignment: planned,
        objective: shortTitle(planned.objective),
        ownerDecision: noDecisionHold ? '' : decisionTitle.isNotEmpty ? decisionTitle : ownerHold,
        technical: noDecisionHold ? ownerHold : technical,
        technicalDetail: noDecisionHold ? ownerHold : detail,
        action: approved ? NextAction.viewApproved : NextAction.none,
        explanation: assignmentStatus(planned, a, p),
      );
    }
    return NextStep(
      lifecycle: NextLifecycle.authorized,
      label: 'Authorized',
      tone: Tone.good,
      assignment: planned,
      objective: shortTitle(planned.objective),
      action: approved ? NextAction.viewApproved : NextAction.none,
      explanation: assignmentStatus(planned, a, p),
    );
  }
  if (planned == null && decisions.isEmpty && isTechnicalHold(post)) {
    // The owner decision cleared; the separate technical failure recorded with it did not.
    final reason = text(post['reason']);
    return NextStep(
      lifecycle: NextLifecycle.blocked,
      label: 'Blocked',
      tone: Tone.bad,
      technical: splitBlocker('x Additionally $reason').technical,
      technicalDetail: reason,
      explanation: 'Your decision is recorded. No next assignment is registered because of the separate technical blocker below; it needs its own fix.',
    );
  }
  if (waiting && decisions.isEmpty && planned == null && a != null && text(a.continuation['blocked_by']) == 'owner_judgment') {
    // The review holds continuation but no owner decision is open: there is nothing for the owner to decide. Say what
    // actually holds the project instead of asking for a decision.
    final reason = text(post['reason'], blockerMessage(a));
    return NextStep(
      lifecycle: NextLifecycle.blocked,
      label: 'Blocked: review hold',
      tone: Tone.bad,
      technical: reason,
      technicalDetail: reason,
      explanation: 'No owner decision is open and no next assignment is registered. The review\'s hold is not an approval you can give; the recorded state is shown below.',
    );
  }
  if (waiting || decisions.isNotEmpty) {
    return NextStep(
      lifecycle: NextLifecycle.awaitingDecision,
      label:
          split.technical.isNotEmpty && decisions.isEmpty && split.owner.isEmpty
          ? 'Blocked'
          : 'Awaiting decision',
      tone: Tone.warn,
      ownerDecision: decisionTitle.isNotEmpty ? decisionTitle : split.owner,
      technical: split.technical,
      technicalDetail: split.raw,
      explanation: 'No next assignment is registered yet.',
    );
  }
  if (p?.latestResult == null) {
    return const NextStep(
      lifecycle: NextLifecycle.notProposed,
      label: 'Not proposed',
      tone: Tone.neutral,
      explanation:
          'Start a task when you are ready. No work is waiting for review.',
    );
  }
  if (r == null) {
    return const NextStep(
      lifecycle: NextLifecycle.notProposed,
      label: 'Not proposed',
      tone: Tone.neutral,
      explanation: 'Waiting for the independent review.',
    );
  }
  final closeout = object(post['closeout_ready']);
  if (post['state'] == 'awaiting_next_action' && closeout.isNotEmpty) {
    // The experiment's outcome is recorded and every evidence item is verified: only its closeout is outstanding.
    final original = text(closeout['execution_id']);
    final runs = (closeout['verification_runs'] as List? ?? const []).length;
    return NextStep(
      lifecycle: NextLifecycle.notProposed,
      label: 'Experiment rejected; closeout ready',
      tone: Tone.neutral,
      explanation:
          'Recorded outcome of $original: valid rejected experiment, candidate ${text(closeout['candidate_disposition'], 'isolated')}. '
          'Every evidence item is verified by $runs reviewed verification run(s). Nothing is running and no owner action is needed. '
          'ChatGPT records the closeout next; ask it to continue if it has not.',
      waitingForChatGpt: true,
      chatgptPrompt:
          'Continue ${p?.id ?? ''}. Call get_pending_handoff for ${p?.id ?? ''} and record the closeout of $original '
          '(record_owner_report, next_action experiment_closed, expected_review_at ${text(closeout['expected_review_at'])}).',
    );
  }
  // Owner (2026-11-24): after an accepted run, with no request waiting, no open decision and nothing running, nothing is
  // waiting for the owner. ChatGPT may still propose on its own; that is not something the owner has to chase.
  final queue = object(a?.raw['request_queue']);
  final queueEmpty = queue.isNotEmpty &&
      queue['running'] == null &&
      objects(queue['waiting']).isEmpty &&
      objects(queue['planned']).isEmpty;
  if (post['state'] == 'awaiting_next_action' &&
      post['next_actor'] == 'reviewer' &&
      post['owner_decision_answered'] != true &&
      decisions.isEmpty &&
      objects(post['open_decisions']).isEmpty &&
      queueEmpty &&
      p?.active == null &&
      reviewOf(p?.latestResult, r).label == 'Accepted') {
    return const NextStep(
      lifecycle: NextLifecycle.notProposed,
      label: nothingWaiting,
      tone: Tone.good,
      explanation:
          'The last run was accepted and no request is waiting. Nothing runs until you add a request (Start Task or a queued request). If ChatGPT proposes a next step on its own, it appears here.',
    );
  }
  if (post['state'] == 'awaiting_next_action' && post['next_actor'] == 'reviewer') {
    final execution = text(post['execution_id']);
    final decided = [
      for (final d in [...decisions, ...closed])
        if (text(d.raw['execution_id']) == execution &&
            text(object(d.raw['resolution'])['at']).isNotEmpty)
          d,
    ]..sort((x, y) => text(object(x.raw['resolution'])['at']).compareTo(text(object(y.raw['resolution'])['at'])));
    final last = decided.lastOrNull;
    final times = [
      text(post['review_at']),
      if (last != null) text(object(last.raw['resolution'])['at']),
    ].where((t) => t.isNotEmpty).toList()..sort();
    final option = text(object(last?.raw['selection'])['option_id']);
    final project = p?.id ?? '';
    final correction = post['owner_decision_answered'] == true;
    return NextStep(
      lifecycle: NextLifecycle.notProposed,
      label: 'Waiting for ChatGPT',
      tone: Tone.warn,
      explanation: correction
          ? 'ChatGPT (the reviewer) must now save a correction proposal, which still needs its own exact approval. ChatGPT does not act on Bridge events by itself, so ask it to continue.'
          : 'ChatGPT (the reviewer) must propose the next step. ChatGPT does not act on Bridge events by itself, so ask it to continue.',
      waitingForChatGpt: true,
      waitingSince: times.isEmpty ? null : DateTime.tryParse(times.last),
      chatgptPrompt: [
        'Continue $project.',
        if (last != null)
          'I ${option.isEmpty ? 'answered' : 'chose option $option on'} decision ${last.id}.',
        'Call get_pending_handoff for $project, then ${correction ? 'save the correction proposal' : 'propose the next assignment'} with propose_next_assignment${execution.isEmpty ? '' : ' (follows $execution)'}.',
      ].join(' '),
    );
  }
  return const NextStep(
    lifecycle: NextLifecycle.notProposed,
    label: 'Not proposed',
    tone: Tone.neutral,
    explanation: 'No next assignment has been published. The existing reviewer must publish one or record an explicit outcome.',
  );
}

enum CurrentKind {
  correctionRunning,
  running,
  queued,
  finalizing,
  awaitingReview,
  ownerAction,
  waitingForChatGpt,
  nothingWaiting,
  blocked,
  ready,
  paused,
  complete,
  idle,
  unread,
}

/// The one authoritative statement of what is happening now and whether the owner must act. Every other card adds
/// detail to it; none restates it. [previousId] is the run a correction re-works: its review stays as recorded and its
/// issues are "being addressed", never resolved, until the correction's own review says otherwise.
class CurrentState {
  const CurrentState({
    required this.kind,
    required this.headline,
    required this.tone,
    required this.ownerMustAct,
    required this.ownerLine,
    required this.detail,
    this.previous,
    this.previousId = '',
    this.command = '',
  });
  final CurrentKind kind;
  final String headline, ownerLine, detail;

  /// One exact command the owner can copy to clear what holds the project (for example switching the checkout back to
  /// its allowed branch); empty when the action is a button or nothing is needed.
  final String command;
  final Tone tone;
  final bool ownerMustAct;
  final Execution? previous;
  final String previousId;
  bool get correcting => previousId.isNotEmpty;
  CurrentState withHeadline(String h) => CurrentState(
    kind: kind,
    headline: h,
    tone: tone,
    ownerMustAct: ownerMustAct,
    ownerLine: ownerLine,
    detail: detail,
    previous: previous,
    previousId: previousId,
    command: command,
  );
}

/// States whose headline is the label the Bridge itself derives and publishes in its events (`projectStatus`), so the
/// Monitor never words a stopping point differently from the Bridge.
const bridgeLabelled = {
  CurrentKind.ownerAction,
  CurrentKind.blocked,
  CurrentKind.ready,
  CurrentKind.paused,
  CurrentKind.complete,
  CurrentKind.idle,
};

const nothingNeeded = 'Nothing needed from you';

/// The headline when the last run was accepted and nothing waits for the owner (2026-11-24).
const nothingWaiting = 'Nothing is waiting for you';

CurrentState currentState(
  Project? p,
  Automation? a,
  Review? r,
  List<OwnerDecision> decisions,
  NextStep next, {
  bool connected = true,
  String readFailure = '',
  String bridgeLabel = '',
}) {
  final now = _currentState(p, a, r, decisions, next, connected: connected, readFailure: readFailure);
  return bridgeLabel.isNotEmpty && bridgeLabelled.contains(now.kind) ? now.withHeadline(bridgeLabel) : now;
}

CurrentState _currentState(
  Project? p,
  Automation? a,
  Review? r,
  List<OwnerDecision> decisions,
  NextStep next, {
  required bool connected,
  required String readFailure,
}) {
  if (p == null) {
    return const CurrentState(
      kind: CurrentKind.idle,
      headline: 'No project selected',
      tone: Tone.neutral,
      ownerMustAct: false,
      ownerLine: nothingNeeded,
      detail: 'Choose a project to see what it is doing.',
    );
  }
  final active = p.active, latest = p.latestResult;
  // A correction stays linked to the run it re-works while it runs and until its own review is recorded.
  final current = active ?? (latest != null && reviewOf(latest, r).label == 'Pending' ? latest : null);
  final previousId = current != null && current.isCorrection ? current.predecessorId : '';
  final previous = previousId.isEmpty ? null : p.executions.where((e) => e.id == previousId).firstOrNull;
  final decisionLine = decisions.isEmpty
      ? ''
      : decisions.length == 1
      ? 'Your decision is needed: ${shortTitle(decisions.single.title, max: 90)}'
      : 'Your decisions are needed (${decisions.length} open)';
  CurrentState make(CurrentKind kind, String headline, Tone tone, String detail, {String owner = ''}) => CurrentState(
    kind: kind,
    headline: headline,
    tone: tone,
    ownerMustAct: owner.isNotEmpty || decisionLine.isNotEmpty,
    ownerLine: owner.isNotEmpty ? owner : decisionLine.isNotEmpty ? decisionLine : nothingNeeded,
    detail: detail,
    previous: previous,
    previousId: previousId,
  );
  if (readFailure.isNotEmpty && a == null) {
    return make(
      CurrentKind.unread,
      'Current state not refreshed',
      Tone.bad,
      'The saved state could not be read, so nothing below is current. Retry the refresh.',
      owner: 'Retry the refresh below',
    );
  }
  if (!connected) {
    return make(
      CurrentKind.unread,
      'Disconnected',
      Tone.bad,
      'The Monitor lost its connection to the Bridge. What is shown is the last state it read; it reconnects on its own.',
    );
  }
  final correcting = previousId.isNotEmpty;
  // Accepted but not started (2026-11-24): always "Waiting for you" with the reason and the exact action, never
  // "Queued" or "Running".
  if (active != null && active.held) {
    final run = active.runStatus;
    final byItself = run['starts_by_itself'] == true;
    final actor = text(run['next_actor'], 'owner');
    return CurrentState(
      kind: CurrentKind.ownerAction,
      headline: 'Waiting for you',
      tone: Tone.warn,
      ownerMustAct: actor == 'owner',
      ownerLine: text(run['next_action'], 'Fix what holds this run; see below'),
      detail: 'Not started: ${shortTitle(active.title, max: 90)}. Why: ${active.heldReason.replaceFirst('Not started: ', '')}'
          '${byItself ? ' Once it is fixed, the run starts by itself; no Resume is needed.' : ''}',
      previous: previous,
      previousId: previousId,
      command: text(run['action_command']),
    );
  }
  // The last run finished on a branch the project does not allow and the checkout is still there.
  if (active == null) {
    final wrong = objects(object(p.raw['automation'])['stopping_points'])
        .where((x) => x['kind'] == 'finished_on_wrong_branch')
        .firstOrNull;
    if (wrong != null) {
      final next = object(wrong['next_action']);
      return CurrentState(
        kind: CurrentKind.ownerAction,
        headline: 'Waiting for you',
        tone: Tone.warn,
        ownerMustAct: true,
        ownerLine: 'Switch the checkout back to its allowed branch',
        detail: '${text(wrong['label'])}. Nothing was reset, stashed or discarded; the run\'s commits stay on its '
            'branch. The next run waits until the checkout is back, then starts by itself.',
        previous: previous,
        previousId: previousId,
        command: text(object(next['control'])['command']),
      );
    }
    // The next queued request waits for a fix of the last task (2026-11-24): "Waiting for a fix" with the reason, the
    // failing check and the one action, never only "Awaiting next assignment".
    // 2026-11-25: read from the stopping point, or straight from the request queue, so a held request is never shown as
    // "nothing running" while the stopping point is still being derived.
    final held = heldRequest(a);
    final fixPoint = objects(object(p.raw['automation'])['stopping_points'])
            .where((x) => x['kind'] == 'queue_waiting_for_fix')
            .firstOrNull ??
        (held == null
            ? null
            : {
                'fix': held['fix'],
                'why': object(held['fix'])['reason'],
                'next_action': {'who': object(held['fix'])['who'], 'action': object(held['fix'])['action']},
              });
    if (fixPoint != null) {
      final next = object(fixPoint['next_action']);
      final fix = object(fixPoint['fix']);
      final checks = [
        for (final c in objects(fix['checks']))
          '${text(c['event_id'])}${text(c['step']).isEmpty ? '' : '/${text(c['step'])}'}: ${text(c['what'])}${text(c['later_passing_check']).isEmpty ? '' : ' (later passing check: ${text(c['later_passing_check'])})'}',
      ];
      final ownerFix = text(next['who']) == 'owner';
      return CurrentState(
        kind: CurrentKind.ownerAction,
        headline: 'Waiting for a fix',
        tone: Tone.warn,
        ownerMustAct: ownerFix,
        ownerLine: ownerFix
            ? 'What happens next: press "Clear this: the later check passed", or let a correction fix it'
            : 'Nothing from you: the reviewer starts the correction run',
        detail: '${text(fix['owner_line'], text(fixPoint['why']))}${checks.isEmpty ? '' : ' Failing: ${checks.join('; ')}.'} ${text(next['action'])}',
        previous: previous,
        previousId: previousId,
      );
    }
  }
  if (active != null) {
    final review = correcting
        ? 'It re-works the issues the independent review found in the previous run. Its own review follows when it finishes.'
        : 'Its independent review follows when it finishes.';
    return switch (active.state) {
      'queued' => make(
        CurrentKind.queued,
        correcting ? 'Correction queued' : 'Queued',
        Tone.neutral,
        'No process start is recorded yet. $review',
      ),
      'running' => make(
        correcting ? CurrentKind.correctionRunning : CurrentKind.running,
        correcting ? 'Correction running' : 'Running',
        Tone.info,
        review,
      ),
      _ => make(
        CurrentKind.finalizing,
        correcting ? 'Correction finished; checking evidence' : 'Finished; checking evidence',
        Tone.info,
        'The process has ended. The Bridge is verifying its evidence, then the independent review is recorded.',
      ),
    };
  }
  switch (next.lifecycle) {
    case NextLifecycle.unread:
      return CurrentState(
        kind: CurrentKind.unread,
        headline: 'Reading current state',
        tone: Tone.neutral,
        ownerMustAct: decisionLine.isNotEmpty,
        // Not known until the saved state is read: never claimed either way.
        ownerLine: decisionLine.isNotEmpty ? decisionLine : 'Checking whether anything is needed from you',
        detail: next.explanation,
        previous: previous,
        previousId: previousId,
      );
    case NextLifecycle.awaitingDecision:
      return make(
        CurrentKind.ownerAction,
        'Waiting for you',
        Tone.warn,
        next.objective.isEmpty ? 'Nothing runs until you act.' : 'Nothing runs until you act on: ${next.objective}',
        owner: switch (next.action) {
          NextAction.reviewProposal => 'Review and approve or decline the proposed assignment',
          _ => decisionLine.isNotEmpty
              ? decisionLine
              : next.ownerDecision.isNotEmpty
              ? 'Your decision is needed: ${shortTitle(next.ownerDecision, max: 90)}'
              : 'Your action is needed; see What happens next',
        },
      );
    case NextLifecycle.blocked:
      final owner = next.ownerDecision.isNotEmpty && decisionLine.isEmpty
          ? 'Your decision is needed: ${shortTitle(next.ownerDecision, max: 90)}'
          : '';
      return CurrentState(
        kind: CurrentKind.blocked,
        headline: next.label.startsWith('Blocked') ? next.label : 'Blocked: ${next.label}',
        tone: Tone.bad,
        ownerMustAct: owner.isNotEmpty || decisionLine.isNotEmpty,
        ownerLine: owner.isNotEmpty
            ? owner
            : decisionLine.isNotEmpty
            ? decisionLine
            : 'No approval from you clears this; the blocker below needs its own fix',
        detail: 'Nothing is running. What happens next shows exactly what holds the project.',
        previous: previous,
        previousId: previousId,
      );
    case NextLifecycle.authorized:
      return make(
        CurrentKind.ready,
        next.label == 'Authorized' ? 'Approved; waiting to start' : next.label,
        Tone.info,
        'The next assignment is approved and starts when every remaining gate passes.',
      );
    case NextLifecycle.complete:
      return make(CurrentKind.complete, next.label, next.tone, 'Nothing is running.');
    default:
  }
  if (next.label == nothingWaiting) {
    return make(CurrentKind.nothingWaiting, nothingWaiting, Tone.good, 'The last run was accepted. Nothing is running and no request is waiting.');
  }
  if (next.waitingForChatGpt) {
    return make(
      CurrentKind.waitingForChatGpt,
      'Waiting for ChatGPT',
      Tone.warn,
      'ChatGPT records the next step but does not act on Bridge events by itself.',
      owner: 'Ask ChatGPT to continue (the message to send is below)',
    );
  }
  if (p.automation == 'paused' || p.automation == 'stopped') {
    return make(
      CurrentKind.paused,
      p.automation == 'paused' ? 'Automation paused' : 'Automation stopped',
      Tone.warn,
      'Nothing starts automatically until automation is resumed.',
    );
  }
  if (latest != null && reviewOf(latest, r).label == 'Pending' && !latest.cancelled && latest.state != 'failed') {
    return make(
      CurrentKind.awaitingReview,
      correcting ? 'Correction finished; awaiting review' : 'Awaiting independent review',
      Tone.neutral,
      correcting
          ? 'The correction has finished. Its independent review decides whether the previous run\'s issues are resolved.'
          : 'The run has finished. The independent reviewer records the verdict next.',
    );
  }
  return make(
    CurrentKind.idle,
    'Nothing running',
    Tone.neutral,
    latest == null ? 'Start a task when you are ready.' : 'Nothing is running.',
  );
}

/// Evidence-backed supporting facts for a result, or an empty list when none were recorded.
List<String> verificationFacts(Json progress, String executionId) {
  if (object(progress['execution'])['id'] != executionId) return const [];
  final prog = object(progress['progress']),
      cases = object(object(prog['tests'])['latest_cases']);
  final done = prog['completed'], total = prog['total'];
  return [
    if (done is num && total is num && total > 0)
      '$done of $total recorded steps verified by evidence.',
    if (cases['passed'] is num && cases['failed'] is num)
      'Latest test run: ${cases['passed']} passed, ${cases['failed']} failed.',
  ];
}

/// Compact completion-delivery status for the Overview; the chronology lives in Details.
({String text, bool attention}) deliveryStatus(
  Json delivery, {
  Json postReview = const {},
}) {
  final stages = objects(delivery['stages']);
  final bad = stages
      .where((s) => s['state'] == 'failed' || s['state'] == 'uncertain')
      .firstOrNull;
  if (bad != null) {
    return (
      text:
          'Completion delivery needs attention: ${text(bad['label'], text(bad['id']))} is ${recordedStateWord(bad['state'])}.',
      attention: true,
    );
  }
  final review = stages.where((s) => s['id'] == 'review').firstOrNull,
      delivered = stages.where((s) => s['id'] == 'delivered').firstOrNull;
  if (text(review?['state']).isNotEmpty && review?['state'] != 'pending') {
    return (
      text: 'Completion recorded and independently reviewed.',
      attention: false,
    );
  }
  if (delivered?['state'] == 'done') {
    return (
      text: 'Completion message confirmed in the ChatGPT conversation.',
      attention: false,
    );
  }
  return (
    text: 'Completion event recorded. Receipt is not confirmed yet.',
    attention: false,
  );
}

String recordedStateWord(dynamic s) => s == 'failed' ? 'failed' : 'uncertain';

bool isTechnicalHold(Json post) =>
    post['state'] == 'blocked' && post['blocked_by'] == 'technical_blocker';

/// What the project is doing now, kept apart from how the previous task ended. "Running" is claimed
/// only for an execution whose process start is recorded.
({String label, String detail, Tone tone}) projectActivity(
  Project? p,
  NextStep next,
) {
  final active = p?.active;
  if (active != null) {
    return switch (active.state) {
      'running' => (
        label: 'Running',
        detail: '${shortTitle(active.title)} has started.',
        tone: Tone.info,
      ),
      'queued' => (
        label: 'Queued, not started',
        detail: 'No process start is recorded yet.',
        tone: Tone.neutral,
      ),
      _ => (
        label: 'Collecting final evidence',
        detail: 'The process has ended; the Bridge is verifying the result.',
        tone: Tone.info,
      ),
    };
  }
  final why = switch (next.lifecycle) {
    NextLifecycle.blocked => 'blocked; see What happens next.',
    NextLifecycle.awaitingDecision => 'waiting for an owner decision.',
    NextLifecycle.authorized => 'the next assignment is authorized but has not started.',
    NextLifecycle.complete => 'the development objective is complete.',
    NextLifecycle.unread => 'the saved assignment state is not read; see What happens next.',
    _ => 'no next assignment has started.',
  };
  return (
    label: 'No task is running',
    detail: why,
    tone: next.lifecycle == NextLifecycle.blocked ? Tone.bad : Tone.neutral,
  );
}

/// The owner's first queued request while it is held for a fix of the last task (status `waiting_for_fix`, with its `fix`:
/// owner_line, checks, action, button), or null (2026-11-25).
Json? heldRequest(Automation? a) {
  final first = objects(object(a?.raw['request_queue'])['waiting']).firstOrNull;
  return first != null && first['status'] == 'waiting_for_fix' && object(first['fix']).isNotEmpty ? first : null;
}
