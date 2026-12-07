import 'lineage.dart';
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import 'event_timeline.dart';
import '../execution/manager.dart';
import 'automation.dart';
import 'autonomy.dart';
import 'batch.dart';
import 'bridge_constants.dart';
import 'completion.dart';
import 'completion_events.dart';
import 'continuation.dart';
import 'owner_authorizations.dart';
import 'recovery.dart';
import 'review_claims.dart';

/// Who asked: an ordinary conversation turn, a ChatGPT scheduled task, a
/// ChatGPT task triggered by a completion event (the MCP event, or the
/// GitHub pull request), or the local CLI.
const handoffSources = [
  'conversation',
  'scheduled_task',
  'mcp_event',
  'github_event',
  'local_cli',
];

/// The one-shot event-triggered sources (one fenced claim rule).
bool _eventSource(String s) => s == 'mcp_event' || s == 'github_event';

/// Internal: what get_completion_event shows a GitHub-triggered task
/// without claiming anything (reading the event never takes the review).
const _githubPreview = 'github_preview';

/// The ChatGPT side of the handoff: one cheap, read-only answer to "is
/// there anything for me to do?", built from completion records, review
/// status and the project's batch. Designed to be polled by a ChatGPT
/// scheduled task inside the orchestrating conversation (the only
/// documented way for that conversation to resume on its own); the bridge
/// itself never starts or resumes ChatGPT.
class HandoffService {
  HandoffService(
    this.manager,
    this.completions,
    this.batches, {
    this.automation,
    this.autonomy,
    ReviewClaims? claims,
  }) : claims = claims ?? ReviewClaims(manager.config.stateDir);

  /// The labelled timestamps of [e]'s completion workflow (machine UTC and America/Los_Angeles).
  Map<String, Object?> timelineOf(Execution e) {
    final state = automation?.read(e.projectId) ?? const <String, Object?>{};
    return eventTimeline(
      e: e,
      stateDir: manager.config.stateDir,
      projectName: manager.config.project(e.projectId)?.name ?? e.projectId,
      record: completions.read(e),
      successors:
          manager
              .recent(e.projectId, limit: 500)
              .where((x) => x.followsExecutionId == e.id)
              .toList()
            ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
      proposals: [
        if (state['planned'] is Map) state['planned'] as Map,
        ...(state['proposal_history'] as List? ?? const []).whereType<Map>(),
      ],
    );
  }

  /// Which path (local Chrome handoff or scheduled task) is reviewing a
  /// finished execution, so the two never review it at the same time.
  final ReviewClaims claims;

  /// Persistent routine-development authorization (no batch needed).
  final AutonomyControl? autonomy;

  /// The user's pause / stop control; it overrides every other action.
  final AutomationControl? automation;

  final ExecutionManager manager;
  final CompletionStore completions;
  final BatchStore batches;

  /// The shared continuation decision (the same one run_claude_task checks).
  late final ContinuationPolicy continuation = ContinuationPolicy(
    manager,
    automation: automation,
    batches: batches,
    autonomy: autonomy,
    recordOf: completions.read,
  );

  String get _path => '${manager.config.stateDir}/handoff.json';

  Map<String, Object?> _state() {
    final f = File(_path);
    if (!f.existsSync()) return {};
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  /// Last check per source (time only), so the user can see whether a
  /// scheduled task is really polling.
  Map<String, Object?> get polls =>
      ((_state()['polls'] as Map?) ?? const {}).cast<String, Object?>();

  void _notePoll(String projectId, String source) {
    final s = _state();
    final polls = ((s['polls'] as Map?) ?? {}).cast<String, Object?>();
    final prev = ((polls[source] as Map?) ?? {}).cast<String, Object?>();
    polls[source] = {
      'last_at': DateTime.now().toUtc().toIso8601String(),
      'project': projectId,
      'count': ((prev['count'] as int?) ?? 0) + 1,
    };
    s['polls'] = polls;
    final tmp = File('$_path.tmp')..writeAsStringSync(jsonEncode(s));
    tmp.renameSync(_path);
  }

  /// [claim] false (read tools such as get_completion_event) only looks:
  /// reading evidence never takes review ownership.
  Future<Map<String, Object?>> pending(
    String projectId, {
    String source = 'conversation',
    bool claim = true,
  }) async {
    if (!handoffSources.contains(source)) source = 'conversation';
    _notePoll(projectId, source);
    final active = manager.activeFor(projectId);
    final recent = manager.recent(projectId, limit: 20);
    final finished = recent.where((e) => !isActive(e.state)).toList();
    for (final e in finished.take(3)) {
      await completions.record(e); // No-op when it already exists.
    }
    final awaiting = completions.awaitingReview(projectId);
    // The one definition of the predecessor (the newest finished execution that really ran, in the effort's own chain).
    final latest = autonomy?.head(projectId) ?? lineageHead(manager, projectId);
    final latestReview = latest == null ? null : completions.reviewOf(latest);
    final batch = batches.active(projectId);
    final blocker = batch == null ? null : batches.peekBlocker(batch);
    final next = latest == null ? null : occupyingSuccessor(manager, latest);
    final cont = continuation.evaluate(projectId);

    final control = automation?.read(projectId) ?? const {'state': 'enabled'};
    final halted = control['state'] != 'enabled';
    const progress =
        'A review must end with one explicit next action: publish a complete next/correction proposal, or record_owner_report with next_action goal_completed, blocked or stopped and expected_review_at/reason. A report alone does not complete continuation. '
        'Post a progress update in this conversation: the execution just '
        'completed, its verified results, the remaining errors, the '
        'complete next assignment prompt (untruncated, with objective and '
        'acceptance criteria), and whether the next cycle was launched, '
        'blocked, paused or stopped. Make the final response self-contained '
        'so it stands alone if earlier commentary is collapsed or hidden: '
        'the independent review result (what changed, evidence, limitations '
        'and what it means for actual answer quality), the complete proposed '
        'assignment (objective, acceptance criteria, tests, exclusions) and '
        'the accurate status (awaiting decision, blocked, authorized, queued, '
        'running or finished). Never claim the owner saw it.';
    String action;
    String instructions;
    Map<String, Object?>? coordination;
    if (active != null) {
      action = 'wait';
      final activeAgent = agentDisplayName(active.agent);
      instructions = active.lifecycle == 'queued'
          ? '$activeAgent task ${active.id} is queued (process start not yet recorded). Do nothing else now and post no update; check again later.'
                '${halted ? ' Automation is ${'${control['state']}'.toUpperCase()}.' : ''}'
          : '$activeAgent is still working on ${active.id} '
                '(${active.lifecycle}, ${active.duration?.inMinutes ?? 0} min). Do '
                'nothing else now and post no update; check again later.'
                '${halted ? ' Automation is ${'${control['state']}'.toUpperCase()}: it finishes normally, but nothing new will start.' : ''}';
    } else if (cont?.block?.code == 'goal_completed') {
      action = 'none';
      instructions = cont!.block!.reason;
    } else if (awaiting.isNotEmpty &&
        (coordination = _coordinate(
              projectId,
              '${awaiting.first['execution_id']}',
              claim
                  ? source
                  : (source == 'github_event' ? _githubPreview : 'local_cli'),
            ))['wait'] !=
            null) {
      action = 'wait';
      instructions = '${coordination['wait']}';
    } else if (awaiting.isNotEmpty) {
      final id = awaiting.first['execution_id'];
      final token = (coordination?['claim'] as Map?)?['generation'];
      final lease = token != null
          ? ' This check holds the review of $id: pass review_token=$token '
                'to set_review_status (a decision with an outdated token is '
                'rejected, never recorded).'
          : source == 'github_event' && !claim
          ? ' First claim it: call get_pending_handoff with project '
                '"$projectId" and source "mcp_event" (from an MCP event) or '
                '"github_event" (from the GitHub pull request). It returns a '
                'review_token when this task may review (the Bridge\'s local '
                'handoff cannot deliver now), or tells it to wait.'
          : '';
      action = 'review';
      instructions =
          'Execution $id finished and has not been reviewed.$lease Call '
          'get_review_evidence (then get_error_report, get_test_evidence or '
          'get_code_changes as needed), judge it against the assignment\'s '
          'acceptance criteria and the architecture rules, and record the '
          'decision with set_review_status. Base the decision on the '
          'verified evidence, not on the agent\'s claims. '
          '${source == 'mcp_event'
              ? 'This run was triggered by the execution.completed event. Two separate messages to the owner, not one: if you have not already said so, post now, before reviewing, "I\'ve received the completion notice. I\'m reviewing the result and evaluating the next steps." (do not wait until the next assignment is written); then do the review and post the outcome (verified results, remaining errors, the review decision and whether the next cycle launched) in this chat; put the same summary in the set_review_status note. This chat is not the owner\'s project conversation: the Bridge reports your recorded outcome there itself (its local handoff, when the Mac can deliver), so record everything the owner needs in set_review_status. After recording it, call get_pending_handoff again (source "mcp_event") and follow it: launch an authorized successor, or stop for the owner; then post the owner report here and record it with record_owner_report. If the owner must decide, set user_decision_required with decision_kind and a decision_operation stating the exact proposed change, why it needs the owner, and the options: that text is the approval request the owner receives. $progress'
              : source == 'github_event'
              ? 'This is an unattended task with no conversation to post in: do the review now, in this run, and put the summary (verified results, remaining errors, next step) in the set_review_status note.'
              : progress}'
          '${halted ? ' Automation is ${'${control['state']}'.toUpperCase()}: review the finished work (the review is never blocked by it), but do not start anything.' : ''}';
    } else if (halted) {
      final stopped = control['state'] == 'stopped';
      action = stopped ? 'stopped' : 'paused';
      instructions =
          'The user ${stopped ? 'STOPPED' : 'PAUSED'} automation for '
          '$projectId (${control['by']}, ${control['at']}). Do not start, '
          'plan or resume anything. If a next assignment is planned, show it '
          'with get_automation_status; only the user can resume.';
    } else if (latest != null &&
        next == null &&
        automation?.postReviewStatus(projectId)['state'] ==
            'experiment_closed') {
      action = 'none';
      instructions =
          'The bounded experiment ran, failed its predeclared criteria and is closed (valid_rejected_experiment, then experiment_closed). acceptance_met stays false, the candidate is isolated, nothing is queued and no successor exists. This is not goal completion: the broader project objective is unresolved. Do not rereview or rerun it. Propose new work only as a different, evidence-backed hypothesis through propose_next_assignment, with its own authority.';
    } else if (latest != null &&
        next == null &&
        automation?.postReviewStatus(projectId)['closeout_ready'] is Map) {
      final closeout = automation!.postReviewStatus(projectId)['closeout_ready'] as Map;
      action = 'record_closeout';
      instructions =
          'Every evidence item of ${closeout['execution_id']} is verified by its independently reviewed verification runs (${(closeout['verification_runs'] as List).join(', ')}) and its valid_rejected_experiment disposition is recorded. '
          'Close the experiment: call record_owner_report with execution_id ${closeout['execution_id']}, next_action experiment_closed, expected_review_at ${closeout['expected_review_at']}, a next_action_reason and the summary you post. '
          'This is not a new assignment: do not propose, rerun or rereview anything.';
    } else if (cont?.block?.code == 'review_disposition') {
      action = 'complete_review_disposition';
      instructions =
          'The independent review exists but its unmet acceptance is unclassified. Classify it truthfully with retained evidence; never manufacture a defect or a rejection to satisfy the state machine. (1) A properly rejected experiment that RAN: record_owner_report with engineering_outcome valid_rejected_experiment, candidate_disposition, stable hypothesis_id and expected_review_at. (2) An actual engineering defect: record needs_correction. Do not rereview a proper investigation or claim acceptance merely to continue. The stored review version to send as expected_review_at is ${latest == null ? '(read it from get_completion_event review.at)' : '${completions.reviewOf(latest)['at']}'}.';
    } else if (latest != null &&
        next == null &&
        batch != null &&
        blocker == null) {
      // Correctable failures continue the batch with a correction.
      final review =
          (completions.read(latest)?[BridgeKeys.review] as Map?) ?? const {};
      final correct =
          autonomy?.kindFor(latest) == ContinuationKinds.correction ||
          review[BridgeKeys.status] == ReviewStatuses.needsCorrection ||
          (review[BridgeKeys.acceptanceMet] == false &&
              (autonomy?.needsDisposition(
                    latest,
                    completions.read(latest) ?? const {},
                  ) ??
                  !validRejectedExperiment(
                    latest,
                    completions.read(latest) ?? const {},
                  )));
      action = correct
          ? HandoffActions.startCorrectionCycle
          : HandoffActions.startNextCycle;
      instructions =
          'The approved batch allows cycle ${batch.cycles.length + 1} of '
          '${batch.maxCycles}. '
          '${correct ? 'The review or the verified evidence of ${latest.id} shows correctable failures: send ONE corrective assignment (continuation_kind="correction", correction_reason, tests_to_rerun) that fixes them; they do not need the user. ' : ''}'
          'If your review found the work acceptable, '
          'send the next substantial assignment with run_claude_task and '
          'follows_execution_id="${latest.id}" (this prevents duplicates). '
          'First show the complete assignment, its objective and acceptance '
          'criteria in this conversation (and record it with '
          'propose_next_assignment), then call run_claude_task with '
          'objective, acceptance_criteria and shown_to_user=true. Stop '
          'instead if anything needs the user.'
          '${_eventSource(source) ? _eventContinuation : ''} $progress';
    } else if (batch != null && blocker != null) {
      action = 'needs_user';
      instructions =
          'The approved batch does not allow another cycle: $blocker Tell '
          'the user what is needed; do not start work.'
          '${_eventSource(source) ? ' $_eventReport' : ''}';
    } else if (latest != null &&
        next == null &&
        batch == null &&
        ((autonomy?.enabled(projectId) ?? false) ||
            cont?.authority == 'experiment')) {
      final kind = autonomy!.kindFor(latest) ?? 'next';
      // The shared decision: run_claude_task checks exactly the same.
      final why = cont?.blockedBecause;
      final rec = completions.read(latest) ?? const {};
      // Records written before recovery assessments existed get one now.
      final recovery =
          (rec['recovery'] as Map?)?.cast<String, Object?>() ??
          (rec.isEmpty ? null : classifyRecovery(latest, rec));
      final recoveryNote = recovery == null
          ? ''
          : ' Recovery assessment of ${latest.id}: ${describeRecovery(recovery)}.'
                '${latest.state.name == 'completed' ? '' : ' A timeout or failed run is recoverable: continue from the preserved partial work (checkpoints, changed files, passing checks) instead of starting over.'}'
                '${cont?.recovery?['state'] == 'authorized' ? ' The owner explicitly authorized recovery after this cancellation (${cont!.recovery!['authorized_at']}); the cancellation and its review stay recorded. Stay within the cancelled assignment\'s limits.' : ''}';
      final denied = ((rec['denied_commands'] as List?) ?? const []).join('; ');
      final exclusion = ((rec['denials_needing_user'] as int?) ?? 0) > 0
          ? ' ${latest.id} hit a protected-operation denial ($denied): the '
                'assignment must exclude that operation entirely and pass '
                'protected_operations_excluded=true; never retry it or reach '
                'it another way. If the remaining work cannot proceed without '
                'it, record user_decision_required instead and ask the user.'
          : '';
      const protectedRule =
          ' Never include protected operations (source-fact decisions, '
          'publishing, production migrations, '
          'credentials, irreversible Git, deleting protected material) '
          'unless an owner authorization in force covers them; stop and ask '
          'the user for those, and for architecture decisions, domain '
          'rules interpretations or missing source evidence. Routine '
          'development operations are authorized permanently and never need '
          'user_decision_required: tests, analyzers, debug builds, '
          'restarting only the project\'s own development services, local '
          'reads and temporary artifacts, code and test corrections.';
      // Unresolved decisions block only their own operations: name them,
      // and how an independent assignment declares itself.
      final pending = cont?.pendingDecisions ?? const [];
      final grants = cont?.authorizations ?? const [];
      final planned = cont?.toJson()['planned'] as Map?;
      final scopeNote = [
        if (pending.isNotEmpty)
          ' Owner decision(s) still pending, each blocking only the work '
              'that depends on it: ${pending.map((d) => '${d['id']} (${d['kind']}; ${d['unresolved']}): ${d['operation']}').join(' | ')}. '
              'Report them to the owner; never decide, approve or work around '
              'them. When the owner explicitly approves or decides one in the '
              'conversation, record it with resolve_user_decision '
              '(decision_id and their own words): a protected-operation '
              'decision is then authorized for exactly its stated operation. '
              'Work that does not depend on them continues without any '
              'declaration (their operations are excluded from the run); '
              'work that needs one passes depends_on_decisions and waits. '
              'When you raise a decision, name what it gates in '
              'decision_blocks.',
        if (grants.isNotEmpty)
          ' Owner authorizations in force (no second approval for work they '
              'cover): ${grants.map((a) => '${a['id']} (${(a['operations'] as List).join(', ')}): ${a['scope']}').join(' | ')}.',
        ' An assignment that performs a protected operation '
            '(${protectedCategories.keys.join(', ')}) declares it in '
            'protected_operations and needs the owner\'s authorization '
            '(authorize_assignment, with their words, only when they approve '
            'it in the conversation), which covers exactly the planned '
            'assignment (with its protected_target); a correction of that '
            'work that itself performs those protected operations declares '
            'them, passes its owner_authorization_id and needs no new '
            'approval. A routine correction declares neither and runs under '
            'standing routine authority (a link kept from an earlier '
            'publication of the same text is removed with '
            'release_owner_authorization_id). A next step, another target or '
            'other protected work needs a new approval.',
        if (planned != null)
          planned['eligible'] == true
              ? ' The planned assignment ("${planned['objective']}") is '
                    'launch-eligible as declared: launch it with '
                    'run_claude_task (same text) now.'
              : ' The planned assignment ("${planned['objective']}") cannot '
                    'start as declared: ${planned['launch_blocked_because']}.',
      ].join();
      final stalled = autonomy!.unproductiveCorrections(latest);
      final reconsider = stalled == 0
          ? ''
          : ' Diagnostic history: the last $stalled corrective attempt(s) '
                'made no measurable progress on the same problems. Do not '
                'repeat them: reconsider the engineering approach (a '
                'different diagnosis, smaller steps, or a different fix); an '
                'identical assignment is refused. If the problem needs the '
                'user, record user_decision_required instead.';
      if (why == null && kind == 'correction') {
        action = 'start_correction_cycle';
        instructions =
            '${cont?.authority == 'experiment' ? 'Owner-authorized experiment conduct' : 'Persistent autonomous development'} is enabled and '
            '${cont?.evidenceConflict == null ? 'your review marked ${latest.id} needs_correction' : 'there is an evidence conflict: ${cont!.evidenceConflict} (get_error_report names the failing test and get_test_evidence the runs; the accepted review stays as recorded)'}. Correctable engineering '
            'failures (failing tests, regressions, unmet criteria) do not '
            'need the user: prepare ONE corrective assignment addressing the '
            'verified failures (get_error_report, get_test_evidence) and the '
            'broader objective, show it completely with its objective and '
            'measurable acceptance criteria, record it with '
            'propose_next_assignment, then call run_claude_task with '
            'follows_execution_id="${latest.id}", continuation_kind='
            '"correction", correction_reason (the failures addressed), '
            'tests_to_rerun, objective, acceptance_criteria and '
            'shown_to_user=true. Keep the review of ${latest.id} as '
            'recorded.$recoveryNote$reconsider$exclusion$protectedRule$scopeNote'
            '${_eventSource(source) ? _eventContinuation : ''} $progress';
      } else if (why == null) {
        action = 'start_next_cycle';
        instructions =
            '${cont?.authority == 'experiment' ? 'Owner-authorized experiment conduct' : 'Persistent autonomous development'} is enabled and ${latest.id} '
            'was accepted. If more routine engineering is warranted, show the '
            'complete next assignment with its objective and acceptance '
            'criteria here, record it with propose_next_assignment, then call '
            'run_claude_task with follows_execution_id="${latest.id}", '
            'objective, acceptance_criteria and shown_to_user=true.'
            '${_eventSource(source) ? _eventContinuation : ''}'
            '$exclusion$protectedRule$scopeNote $progress';
      } else if (cont?.block?.code == 'owner_recovery') {
        action = 'needs_user';
        instructions =
            'The owner cancelled ${latest.id}; nothing continues '
            'automatically.$recoveryNote Tell the owner what the review '
            'found and ask whether to recover. Only when the owner explicitly '
            'authorizes recovery in this conversation, call '
            'authorize_cancelled_execution_recovery with execution_id='
            '"${latest.id}" and their own words in user_request (never from '
            'an event-triggered or scheduled run, and never from a general '
            'instruction to resume). That authorizes one successor of '
            '${latest.id} and nothing else: resume_automation does not lift a '
            'cancellation, and protected operations, user decisions and the '
            'cancelled assignment\'s limits stay in force. Then call '
            'get_pending_handoff again.';
      } else if (cont?.plannedBlock?.code == 'technical_blocker') {
        action = HandoffActions.blocked;
        instructions =
            'The planned assignment cannot start: $why.$recoveryNote '
            'Do not start or rerun work until the blocker is resolved.'
            '${_eventSource(source) ? ' $_eventReport' : ''}';
      } else {
        action = 'needs_user';
        instructions =
            'The current assignment cannot continue: $why.$recoveryNote '
            '${cont?.eligible == true ? 'Independent routine work remains eligible under existing authority, but this does not authorize or launch the saved protected assignment. ' : ''}Tell '
            'the user what is needed; do not start work.'
            '${why.contains('user decision dec-') ? ' A protected-operation decision is authorized by the owner\'s explicit approval of it in the conversation (resolve_user_decision with decision_id and their own words; bound to exactly its stated operation), or resolved when an owner-authorized plan naming it completes (the bridge verifies the run), or, if it only asks for a routine development operation the owner authorized permanently (tests, debug builds, the project\'s development services), with apply_standing_authorization (decision_id, category, reason), which the bridge refuses for anything consequential; then call get_pending_handoff again. A judgment decision is resolved only by the user\'s own words (resolve_user_decision). A general instruction to continue resolves neither.' : ''}'
            '${why.contains('user decision is required') && recovery?['recoverable'] == true ? ' If that decision was recorded only because the execution failed or timed out, which is now a correctable failure, ask the user whether to re-review it as needs_correction so a corrective cycle can continue from the partial work.' : ''}'
            '${_eventSource(source) ? ' Do not start anything. $_eventReport' : ''}';
      }
    } else if (latest != null && next == null) {
      action = 'propose_next';
      instructions =
          'The latest execution ${latest.id} is reviewed '
          '(${latestReview?['status']}). No batch is approved, so propose '
          'the next assignment to the user; start it only if they authorize '
          'it. Persist the full fields with propose_next_assignment, naming '
          'follows_execution_id="${latest.id}". The owner approves the exact '
          'proposal_id with submit_assignment_decision (outcome approve or '
          'reject, user_request quoting their own words); approval launches '
          'through the usual gates without copying the prompt. Never submit '
          'that decision from an event-triggered or scheduled run.';
    } else {
      action = 'none';
      instructions = 'Nothing is waiting. No task is running.';
    }
    // One consistent explanation: a recorded post-review disposition that waits
    // for the owner is the durable state, so no branch above may still offer a
    // launch (start_next_cycle / start_correction_cycle / propose_next) for it.
    final recorded = latest == null || next != null
        ? null
        : automation?.postReviewStatus(projectId);
    if (recorded?['state'] == 'waiting_for_owner' &&
        const [
          'start_next_cycle',
          'start_correction_cycle',
          'propose_next',
        ].contains(action)) {
      action = 'needs_user';
      instructions =
          'Execution ${latest!.id} is reviewed and its post-review disposition is waiting_for_owner: ${recorded!['reason'] ?? 'an owner decision is open'}'
          '${recorded['decision_id'] == null ? '' : ' (decision ${recorded['decision_id']})'}. '
          'Do not launch a successor for work that depends on it and do not record a second disposition; the owner answers in the Monitor or in this conversation. '
          'Work that does not depend on that decision is not offered by this handoff: publish it explicitly with propose_next_assignment (declare independent_of_decisions) if it is warranted.';
    }
    // The owner-facing report is a separate, recoverable stage: it is pending
    // until ChatGPT states it posted it, and a failed attempt stays visible.
    final latestRecord = latest == null ? null : completions.read(latest);
    final reviewedLatest =
        latest != null &&
        latestReview != null &&
        latestReview['status'] != null &&
        latestReview['status'] != 'not_reviewed' &&
        latestReview['status'] != 'not_finished';
    final postedReport = (latestRecord?['owner_report'] as Map?)
        ?.cast<String, Object?>();
    final reportFailures =
        ((latestRecord?['owner_report_failures'] as List?) ?? const [])
            .whereType<Map>()
            .toList();
    final ownerReport = !reviewedLatest
        ? null
        : {
            'state': postedReport != null
                ? 'posted'
                : reportFailures.isNotEmpty
                ? 'failed'
                : 'pending',
            'execution_id': latest.id,
            'recorded_at': postedReport?['recorded_at'],
            'failed_attempts': reportFailures.length,
            'last_failure': reportFailures.isEmpty ? null : reportFailures.last,
            'note':
                'posted means ChatGPT stated it posted the report; the Bridge cannot confirm the owner saw it or received a push.',
          };
    if (ownerReport != null &&
        ownerReport['state'] != 'posted' &&
        !const ['wait', 'review', 'none'].contains(action)) {
      instructions =
          '$instructions Owner report: the report for ${latest!.id} is ${ownerReport['state']}. Post it in this conversation as one self-contained message (decision, evidence, limits, the complete next assignment and the current status) and open it with the timeline.report_opening sentence (Pacific time; publication is never receipt), then call record_owner_report (report_status "failed" with failure_reason if you could not post it). Recovering the report never reruns or rereviews the execution and approves nothing.';
    }
    // The owner already answered the review's decision: say so, so the reviewer neither asks again nor reads the answer
    // as an assignment approval.
    final answeredPost = recorded?['owner_decision_answered'] == true
        ? recorded
        : null;
    final answeredNote = answeredPost?['owner_decision_answered'] == true
        ? 'The owner already authorized decision ${answeredPost!['decision_id']} (${answeredPost['authorization_id']}) for one bounded correction; do not ask them for it again. That authorization approves no assignment and started nothing: you (the reviewer) save the correction proposal with propose_next_assignment, stay within the decision\'s stated limits (do not expand the reviewed baseline to pass; a genuinely new allowance needs its own owner decision), and every protected operation the proposal declares still needs its own exact authorization. '
        : '';
    final authorized =
        action == 'start_next_cycle' || action == 'start_correction_cycle';

    return {
      'project': projectId,
      'action': action,
      'post_review': automation?.postReviewStatus(projectId),
      // One reconciled statement of what can happen next. Authority (what the owner's standing authorization would
      // allow) is `authority_permits`; readiness is `actionable_state`, which includes any recorded evidence blocker.
      'readiness': () {
        final c = cont?.toJson();
        final open = [
          for (final d
              in autonomy?.decisions?.open(projectId) ??
                  const <Map<String, Object?>>[])
            {'id': d['id'], 'state': d['state'], 'kind': d['kind']},
        ];
        return {
          'authority_permits': c?['authority_permits'],
          'actionable_state': c?['actionable_state'],
          'actionable': c?['actionable'] == true,
          'blocked_by': c?['blocked_by'],
          'stages': c?['stages'],
          'open_owner_decisions': open,
          'owner_decision_open': open.isNotEmpty,
        };
      }(),
      'owner_report': ownerReport,
      'engineering_outcome': latest == null
          ? null
          : engineeringOutcome(latest, completions.read(latest) ?? const {}),
      'review_disposition': latest == null
          ? null
          : completions.read(latest)?['review_disposition'],
      'timeline': latest == null ? null : timelineOf(latest),
      'execution_hypothesis_id': latest?.continuation?['hypothesis_id'],
      'instructions':
          '$answeredNote${latest != null && validRejectedExperiment(latest, completions.read(latest) ?? const {})
              ? 'The experiment was properly evaluated and rejected; acceptance_met remains false. The previous production baseline is preserved. Plan a different evidence-backed hypothesis (hypothesis_id) through propose_next_assignment; do not manufacture success or correct already-reverted code. '
              : ''}$instructions${latest != null && next == null && automation?.postReviewStatus(projectId)['state'] == 'awaiting_next_action' && action != 'record_closeout' ? ' Finish the post-review decision: publish a complete proposal or use record_owner_report with next_action, next_action_reason and expected_review_at. A report alone leaves this handoff pending; do not rereview or rerun the finished execution.' : ''}',
      'checked_at': DateTime.now().toUtc().toIso8601String(),
      'source': source,
      'autonomous_development': autonomy == null
          ? null
          : {
              'user_decisions': latest == null
                  ? const []
                  : [
                      for (final d
                          in autonomy!.decisions?.forExecution(latest) ??
                              const <Map<String, Object?>>[])
                        {
                          'id': d['id'],
                          'kind': d['kind'],
                          'state': d['state'],
                          'operation': d['operation'],
                          'unresolved': d['unresolved'],
                          'authorization': d['authorization'],
                        },
                    ],
              'enabled': autonomy!.enabled(projectId),
              'next_cycle_kind': latest == null
                  ? null
                  : autonomy!.kindFor(latest),
              'next_cycle_blocked_because': cont?.blockedBecause,
              // Independent routine work is judged without the saved proposal's own scope: a proposal that depends on
              // a pending decision must not make unrelated work look blocked ("a decision blocks only what depends on it").
              'independent_routine_work_eligible':
                  autonomy!.enabled(projectId) &&
                  cont != null &&
                  cont.reviewed &&
                  cont.successor == null &&
                  latest != null &&
                  continuation
                          .launchBlock(
                            projectId,
                            follows: latest.id,
                            kind: cont.kind ?? 'next',
                            protectedExcluded: true,
                          )
                          .block ==
                      null,
            },
      'automation': {
        'state': control['state'],
        'changed_by': control['by'],
        'changed_at': control['at'],
      },
      'planned_assignment': (control['planned'] as Map?) == null
          ? null
          : {
              'status': (control['planned'] as Map)['status'],
              'objective': (control['planned'] as Map)['objective'],
              'full_prompt': 'get_automation_status',
            },
      'active_execution': active == null
          ? null
          : {
              'id': active.id,
              'state': active.lifecycle,
              'started_at': active.startedAt?.toIso8601String(),
              'minutes': active.duration?.inMinutes,
            },
      'awaiting_review': awaiting.take(5).toList(),
      'review_coordination': coordination == null
          ? null
          : ({...coordination}..remove('wait')),
      'latest_finished': latest == null
          ? null
          : {
              'id': latest.id,
              'state': latest.lifecycle,
              'finished_at': latest.finishedAt?.toIso8601String(),
              'review': latestReview,
              'next_execution_id': next?.id,
            },
      'batch': batch == null
          ? null
          : {
              ...batches.describe(batch),
              'next_cycle_allowed': blocker == null,
              'blocked_because': blocker,
            },
      // The one continuation of the latest execution (ContinuationPolicy:
      // the same decision run_claude_task enforces), from its recorded
      // review, the owner's controls and authorizations; fetching or
      // re-delivering its completion event changes nothing here.
      'continuation': cont == null
          ? null
          : {
              ...cont.toJson(),
              'idempotency':
                  'One successor per predecessor: run_claude_task with '
                  'follows_execution_id="${cont.predecessor.id}" starts it once and '
                  'refuses a second launch (naming the existing one). A '
                  'repeated or already-acknowledged completion event never '
                  'blocks or repeats it.',
            },
      'safety':
          'An acknowledgement or a claim is not a review: only a decision '
          'recorded with set_review_status counts. Never deploy, publish, delete protected data or change '
          'infrastructure; those need the user. '
          '${authorized ? 'The Bridge needs no further confirmation for this successor: ${cont?.authority == 'experiment' ? 'the owner’s bounded experiment conduct authorization' : 'the owner\'s approved batch or persistent autonomous development'} authorizes it, and every Bridge gate is checked again at launch. Other write actions still need the user\'s confirmation in ChatGPT.' : 'Write actions still need the user\'s confirmation in ChatGPT.'}',
    };
  }

  /// Added to a continuation answer for an event-triggered run, which has no
  /// user waiting to type "continue".
  static const _eventContinuation =
      ' This event-triggered run may launch it now, in this run: do not wait '
      'for a later message. An earlier fetch of the completion event '
      '(event.duplicate) does not matter. If you cannot launch, say exactly '
      'why in this chat; the continuation then stays authorized and visible '
      'for the next path that checks. Launching never waits for the owner\'s '
      'project conversation or the Mac. $_eventReport';

  /// How an event-triggered run reports to the owner: its own Work chat is
  /// the supported owner-facing destination (MCP Events has no way to post
  /// into another conversation); record_owner_report makes that report a
  /// durable record. The Bridge also forwards a copy to the owner's project
  /// conversation when its Mac can deliver, never as a prerequisite.
  static const _eventReport =
      'Finally post the owner report in this chat (review decision, verified '
      'results, remaining errors, any approval request with its decision id, '
      'proposal and options, and the successor id if one launched), then call '
      'record_owner_report once with execution_id, that summary, decision_id '
      'and successor_execution_id. This chat is the owner\'s cloud report.';

  /// Claims the review of [exec] for the caller's path, or says why it must
  /// wait (the other path holds it and was not seen idle). There is no
  /// expiry: see [ReviewClaims]. `local_cli` only looks.
  Map<String, Object?> _coordinate(
    String projectId,
    String exec,
    String source,
  ) {
    final handoff = _handoffRecord(exec);
    final delivery = handoff == null
        ? null
        : {
            'event_id': handoff['event_id'],
            'state': handoff['state'],
            'submitted_at': handoff['submitted_at'],
            'waiting_because': handoff['state'] == 'waiting'
                ? handoff['error']
                : null,
          };
    if (source == 'local_cli') {
      return {
        'execution_id': exec,
        'claim': switch (claims.active(exec)) {
          final c? => _brief(c),
          null => null,
        },
        'local_delivery': delivery,
      };
    }
    // The GitHub-triggered task reviews only when the local Chrome handoff
    // cannot deliver now (Mac locked or asleep, Chrome closed, a composer
    // draft, a failing delivery) or does not exist. While the local path
    // is delivering, or may already have delivered, it waits: one review,
    // in the owner's conversation.
    // ("pending", not yet tried, is claimable: if the task then stalls, the
    // local agent takes the claim over at once, fenced.)
    const delivering = {'delivering', 'delivered', 'uncertain'};
    if ((_eventSource(source) || source == _githubPreview) &&
        delivering.contains(handoff?['state']) &&
        (claims.active(exec) == null ||
            ReviewClaims.ownerOf(claims.active(exec)!) == ReviewClaims.local)) {
      return {
        'execution_id': exec,
        'claim': null,
        'local_delivery': delivery,
        'wait':
            'The Bridge is delivering $exec to the owner\'s ChatGPT '
            'conversation (local handoff ${handoff!['state']}), which reviews '
            'it there. Do not start a review from this task; end the run.',
      };
    }
    if (source == _githubPreview) {
      // Read-only: shows who holds the review, holds nothing itself.
      return {
        'execution_id': exec,
        'claim': null,
        'claimed_by_other': switch (claims.active(exec)) {
          final c? => _brief(c),
          null => null,
        },
        'local_delivery': delivery,
      };
    }
    // The MCP Events subscription is the preferred reviewer of a
    // completion it received: a conversation's or the scheduled task's
    // check leaves the unclaimed review to its event-triggered task
    // (reserving nothing) until that task shows no sign of starting.
    if (!_eventSource(source) &&
        claims.eventPathExpected(exec, projectId) &&
        claims.deferToEventTask(
          exec,
          source == 'scheduled_task'
              ? ReviewClaims.scheduledTask
              : ReviewClaims.conversation,
        )) {
      return {
        'execution_id': exec,
        'claim': null,
        'local_delivery': delivery,
        'wait':
            'The completion of $exec was delivered to the project\'s MCP '
            'Events subscription; its event-triggered task reviews it and '
            'posts the report in its own chat. This check reserved nothing: '
            'do not start a review now (status and evidence stay readable). '
            'If that task has not started the review by your next check, '
            'that check takes the review over.',
      };
    }
    final holder = source == 'scheduled_task'
        ? ReviewClaims.cloud
        : _eventSource(source)
        ? ReviewClaims.eventTask
        : ReviewClaims.chat;
    final r = claims.claim(
      exec,
      holder,
      observer: source == 'scheduled_task'
          ? ReviewClaims.scheduledTask
          : _eventSource(source)
          ? ReviewClaims.eventTask
          : ReviewClaims.conversation,
      eventId: handoff?['event_id'] as String?,
      localIsWaiting: handoff?['state'] == 'waiting',
      // The route the caller declared (mcp_event and github_event share one
      // holder), so the history shows which path reviewed.
      route: source,
    );
    final c = r.claim;
    String? wait;
    final owner = ReviewClaims.ownerOf(c);
    if (!r.granted && owner == ReviewClaims.eventTask) {
      wait =
          'A ChatGPT task triggered by the completion event is '
          'reviewing $exec (generation ${c['generation']}, since '
          '${c['claimed_at']}). Do not start a second review now; if it '
          'makes no progress before your next check, that check takes the '
          'review over.';
    } else if (!r.granted && owner == ReviewClaims.local) {
      wait =
          'The local Chrome handoff delivered $exec to the conversation'
          '${handoff?['submitted_at'] == null ? '' : ' at ${handoff!['submitted_at']}'}'
          ' and that review is in progress (generation ${c['generation']}). '
          'Do not start a second review and post nothing; check again at '
          'the next run. If no review progress is visible by then, the next '
          'check takes the review over.';
    } else if (!r.granted && owner == ReviewClaims.chat) {
      wait =
          'A ChatGPT conversation is reviewing $exec (generation '
          '${c['generation']}, since ${c['claimed_at']}). Do not start a '
          'second review now; if it makes no progress before your next '
          'check, that check takes the review over.';
    } else if (!r.granted && owner == ReviewClaims.cloud) {
      wait =
          'ChatGPT\'s scheduled task is reviewing $exec (generation '
          '${c['generation']}, since ${c['claimed_at']}). Do not start a '
          'second review now. If you check again and it has made no '
          'progress meanwhile, the review passes to you.';
    } else if (!r.granted) {
      wait = 'Nothing to review for $exec: ${r.reason}.';
    }
    return {
      'execution_id': exec,
      'claim': r.granted ? _brief(c) : null,
      'review_token': r.token,
      'took_over': r.tookOver,
      'claimed_by_other': r.granted || c['state'] != 'claimed'
          ? null
          : _brief(c),
      'local_delivery': delivery,
      'wait': wait,
    };
  }

  static Map<String, Object?> _brief(Map<String, Object?> c) => {
    'holder': c['holder'],
    'generation': c['generation'],
    'claimed_at': c['claimed_at'],
    'renewed_at': c['renewed_at'],
  };

  Map<String, Object?>? _handoffRecord(String exec) {
    final f = File(
      '${manager.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(exec)}.json',
    );
    if (!f.existsSync()) return null;
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }
}
