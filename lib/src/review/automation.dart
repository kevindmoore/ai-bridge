import 'request_queue.dart';
import 'saved_proposals.dart';
import 'lineage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../agents/agent_adapter.dart';
import '../config.dart';
import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../errors.dart';
import '../execution/manager.dart';
import '../execution/milestone_identity.dart';
import '../log.dart';
import '../projects/assignment_target.dart';
import '../state_file.dart';
import '../state_lock.dart';
import '../security/redact.dart';
import 'autonomy.dart';
import 'batch.dart';
import 'bridge_constants.dart';
import 'completion.dart';
import 'canonical.dart';
import 'continuation.dart';
import 'external_progress.dart';
import 'owner_authorizations.dart';
import 'successor_verification.dart' show verificationRuns;

const automationStates = ['enabled', 'paused', 'stopped'];

/// The user's control over autonomous continuation per project: enabled,
/// paused or stopped. Paused and stopped both mean "nothing new starts; a
/// running task finishes normally and its completion, evidence and review
/// continue" (stopped additionally ends the owner's expectation of
/// continuation until an explicit Resume). Cancelling an execution is a
/// separate control ([cancelExecution]). Persisted, so it survives
/// restarts, and checked synchronously by the execution manager both when a
/// task is accepted and immediately before its process is spawned, so a
/// Stop can never race with a launch. Only an explicit Resume re-enables
/// work, and Resume itself never starts anything.
class AutomationControl {
  AutomationControl(this.manager, {this.batches, this.completions});

  final ExecutionManager manager;
  final BatchStore? batches;
  final CompletionStore? completions;

  /// Persistent autonomous development (status only; its gate lives in
  /// run_claude_task).
  AutonomyControl? autonomy;
  final StreamController<String> _changes = StreamController.broadcast();

  /// Project ids whose automation state or planned assignment changed.
  Stream<String> get changes => _changes.stream;

  void dispose() => _changes.close();

  /// The independent technical failure a reviewer's blocker text joins to an
  /// owner decision ("… Additionally X failed: '…'"), or null when none.
  static String? technicalBlockerOf(String reason) {
    final parts = reason.trim().split(RegExp(r'\s*\bAdditionally,?\s+'));
    if (parts.length < 2) return null;
    final technical = parts.sublist(1).join(' ').trim();
    return technical.isEmpty ? null : technical;
  }

  /// The owner decisions a record is tied to: the decision its post-review names and the decisions its launch
  /// continuation recorded (the ones it depends on, was declared independent of, or excluded).
  Set<String> linkedDecisionIds(Map<String, Object?> record) {
    final out = <String>{};
    final post = (record['post_review'] as Map?)?['decision_id'];
    if (post != null) out.add('$post');
    final id = record['execution_id'];
    final cont = id == null ? null : manager.get('$id')?.continuation;
    final scope = cont?['scope'] as Map?;
    for (final list in [
      scope?['depends_on_decisions'],
      scope?['independent_of_decisions'],
    ]) {
      for (final d in (list as List? ?? const [])) {
        out.add('$d');
      }
    }
    for (final d
        in (cont?['excluded_decisions'] as List? ?? const [])
            .whereType<Map>()) {
      if (d['id'] != null) out.add('${d['id']}');
    }
    return out;
  }

  /// Every unresolved owner decision of the project, read from the decision registry, each tagged `linked` when the
  /// record's lineage names it. `scope` states what it gates: it blocks only the operation that depends on it.
  List<Map<String, Object?>> openDecisionsFor(
    String projectId,
    Map<String, Object?> record,
  ) {
    final linked = <String>{};
    Map<String, Object?>? r = record;
    final seen = <String>{};
    while (r != null) {
      final id = r['execution_id'];
      if (id == null || !seen.add('$id')) break;
      linked.addAll(linkedDecisionIds(r));
      final follows = manager.get('$id')?.followsExecutionId;
      final prior = follows == null ? null : manager.get(follows);
      r = prior == null ? null : completions?.read(prior);
    }
    return [
      for (final d
          in autonomy?.decisions?.open(projectId) ??
              const <Map<String, Object?>>[])
        {
          'id': d['id'],
          'state': d['state'],
          'kind': d['kind'],
          'operation': d['operation'],
          'raised_by': d['execution_id'],
          'linked_to_lineage': linked.contains(d['id']),
          'scope':
              'Gates only the operation it concerns; independent work continues.',
        },
    ];
  }

  /// A review is not a completed development decision. Never infer completion
  /// from a report, an accepted milestone or the absence of a proposal.
  Map<String, Object?> postReviewStatus(String projectId) {
    final status = _postReviewStatus(projectId);
    // Every state states the open owner decisions from the registry, so a
    // waiting, blocked or proposed state never reads as if no decision were open.
    if (status.containsKey('open_decisions')) return status;
    final cont = continuation.evaluate(projectId);
    final record = cont == null ? null : completions?.read(cont.predecessor);
    if (record == null || faultOf(record) != null) return status;
    final open = openDecisionsFor(projectId, record);
    return {
      ...status,
      'open_decisions': open,
      'owner_decision_open': open.isNotEmpty,
    };
  }

  Map<String, Object?> _postReviewStatus(String projectId) {
    final cont = continuation.evaluate(projectId);
    if (cont == null || !cont.reviewed) return {'state': 'awaiting_review'};
    if (cont.successor != null) {
      return {'state': 'continuing', 'execution_id': cont.successor!.id};
    }
    if (cont.block?.code == 'review_disposition') {
      return {
        'state': 'awaiting_review_disposition',
        'reason': cont.block!.reason,
      };
    }
    if (stateOf(projectId) != 'enabled') {
      return {'state': stateOf(projectId), 'reason': blocker(projectId)};
    }
    if (cont.block?.code == 'batch' &&
        batches?.read(projectId)?.status == 'complete') {
      return {'state': 'stopped', 'reason': cont.block!.reason};
    }
    if (const [
      'owner_judgment',
      'owner_recovery',
      'protected_operation',
    ].contains(cont.block?.code)) {
      return {
        'state': 'waiting_for_owner',
        'blocked_by': cont.block!.code,
        'reason': cont.block!.reason,
      };
    }
    if (cont.planned != null) {
      return {
        'state': cont.plannedBlock == null
            ? 'proposed'
            // The same name the reconciler and handoff give a completed goal holding the plan.
            : cont.plannedBlock!.code == 'goal_completed'
            ? 'goal_completed'
            : const [
                'assignment_approval',
                'owner_judgment',
                'protected_operation',
                'owner_recovery',
              ].contains(cont.plannedBlock!.code)
            ? 'waiting_for_owner'
            : 'blocked',
        'proposal_id': cont.planned!['proposal_id'],
        'reason': cont.plannedBlock?.reason,
      };
    }
    final record = completions?.read(cont.predecessor);
    final decision = record?['post_review'] as Map?;
    if (decision != null &&
        decision['review_at'] == cont.review['at'] &&
        decision['effort_id'] ==
            (autonomy?.read(projectId)['development_effort'] as Map?)?['id']) {
      if (decision['outcome'] == 'goal_completed' &&
          cont.block?.code == 'goal_completed') {
        return {...decision, 'state': 'goal_completed'};
      }
      if (decision['outcome'] == 'blocked' &&
          autonomy?.decisions
                  ?.open(projectId)
                  .any((d) => d['id'] == decision['decision_id']) ==
              true) {
        return {...decision, 'state': 'waiting_for_owner'};
      }
      if (decision['outcome'] == 'experiment_closed' &&
          validRejectedExperiment(cont.predecessor, record ?? const {})) {
        // A bounded experiment that ran and failed its criteria is closed: the candidate is stopped and isolated, acceptance
        // stays false, nothing is queued, and the broader objective is NOT resolved (this is never goal_completed).
        return {
          ...decision,
          'state': 'experiment_closed',
          'execution_id': cont.predecessor.id,
          'authority': cont.authority,
          'candidate_closed': true,
          'objective_resolved': false,
          'acceptance_met': false,
          'hypothesis_id':
              (record?['review_disposition'] as Map?)?['hypothesis_id'],
        };
      }
      if (decision['outcome'] == 'stopped' && stateOf(projectId) != 'enabled') {
        return {...decision, 'state': stateOf(projectId)};
      }
      // The owner decision is resolved, but a separate technical failure the
      // reviewer recorded with it (no successor was registered) is still
      // unresolved: clearing the decision must not erase it.
      if (decision['outcome'] == 'blocked') {
        final technical = technicalBlockerOf('${decision['reason'] ?? ''}');
        if (technical != null) {
          return {
            ...decision,
            'state': 'blocked',
            'blocked_by': 'technical_blocker',
            'reason': technical,
            'owner_decision_resolved': true,
            'execution_id': cont.predecessor.id,
            'authority': cont.authority,
          };
        }
      }
    }
    // The latest work is the final, reviewed verification run of an experiment the reviewer closed after it: the
    // recorded closure of that experiment is the project's outcome, not a missing next action.
    if (decision == null) {
      final original = completions?.verificationCloseoutOriginal(cont.predecessor);
      final closedRecord = original == null ? null : completions!.read(original);
      final closure = closedRecord?['post_review'] as Map?;
      // Recorded after the final run finished: an ordinary run that follows an already-closed experiment never inherits it.
      final closedAfter = DateTime.tryParse('${closure?['at'] ?? ''}');
      if (original != null &&
          closure?['outcome'] == 'experiment_closed' &&
          closedAfter != null &&
          cont.predecessor.finishedAt != null &&
          closedAfter.isAfter(cont.predecessor.finishedAt!) &&
          closure?['review_at'] == (closedRecord!['review'] as Map?)?['at'] &&
          closure?['effort_id'] ==
              (autonomy?.read(projectId)['development_effort'] as Map?)?['id']) {
        return {
          ...closure!,
          'state': 'experiment_closed',
          'execution_id': original.id,
          'closed_after_verification_run': cont.predecessor.id,
          'verification_runs': [
            for (final r in verificationRuns(manager, original, closure['review_at']).runs) r.id,
          ],
          'authority': cont.authority,
          'candidate_closed': true,
          'objective_resolved': false,
          'acceptance_met': false,
          'hypothesis_id':
              (closedRecord['review_disposition'] as Map?)?['hypothesis_id'],
        };
      }
      if (original != null && closure == null) {
        // Not closed yet, but nothing else is owed: the recorded disposition is the outcome, and the reviewer's one
        // remaining act is the closeout of the original (not a new assignment for the verification run).
        final at = (closedRecord!['review'] as Map?)?['at'];
        final disposition = closedRecord['review_disposition'] as Map;
        final verified = [for (final r in verificationRuns(manager, original, at).runs) r.id];
        return {
          'state': 'awaiting_next_action',
          'execution_id': cont.predecessor.id,
          'next_actor': 'reviewer',
          'next_actor_label': 'ChatGPT (the independent reviewer)',
          'next_action': 'record_owner_report',
          'closeout_ready': {
            'execution_id': original.id,
            'expected_review_at': at,
            'outcome': disposition['outcome'],
            'hypothesis_id': disposition['hypothesis_id'],
            'candidate_disposition': disposition['candidate_disposition'],
            'disposition_reason': disposition['reason'],
            'verification_runs': verified,
            'next_action': 'experiment_closed',
          },
          'reason':
              'Every evidence item of ${original.id} is verified by its independently reviewed verification runs (${verified.join(', ')}) and its valid_rejected_experiment disposition is recorded. '
              'Close it: record_owner_report with execution_id ${original.id}, next_action experiment_closed, expected_review_at $at and next_action_reason. '
              'This is not a new assignment; do not rerun or rereview anything.',
          'authority': cont.authority,
          'review_at': cont.review['at'],
        };
      }
    }
    final answer = autonomy?.answeringDecision(
      projectId,
      cont.predecessor,
      cont.review,
    );
    if (answer != null) {
      // The owner answered the review's decision (a decision-scoped authorization). That is not an assignment approval
      // and nothing has started: the reviewer's next act is to save a correction proposal, which passes every gate again.
      return {
        'state': 'awaiting_next_action',
        'execution_id': cont.predecessor.id,
        'next_actor': 'reviewer',
        'next_actor_label': 'ChatGPT (the independent reviewer)',
        'next_action': 'propose_next_assignment',
        'owner_decision_answered': true,
        'decision_id': answer.decisionId,
        'authorization_id': answer.authorizationId,
        'assignment_approved': false,
        'work_started': false,
        'reason':
            'The owner authorized decision ${answer.decisionId} (${answer.authorizationId}); that is not an approval of any assignment and nothing has started. The review stays as recorded (acceptance not met). Next: the reviewer (ChatGPT) saves one bounded correction proposal with propose_next_assignment (continuation_kind correction, follows ${cont.predecessor.id}). ${cont.authority == 'manual' ? 'The proposal then needs its own exact owner approval' : 'A launch then passes the routine launch gates'}, and any protected operation it declares needs its own exact authorization; do not rerun or rereview this execution.',
        'authority': cont.authority,
        'authority_note':
            'The authorization permits the bounded correction within the decision\'s stated limits; it covers no launch. The Bridge launches only a saved proposal that passes every gate.',
        'review_at': cont.review['at'],
      };
    }
    return {
      'state': 'awaiting_next_action',
      'execution_id': cont.predecessor.id,
      'next_actor': 'reviewer',
      'next_actor_label': 'ChatGPT (the independent reviewer)',
      'reason':
          'Review completed; no successor assignment or explicit goal/decision outcome was published. Call propose_next_assignment, or record_owner_report with next_action and the current expected_review_at. Do not rerun or rereview this execution.',
      'authority': cont.authority,
      'authority_note': cont.authority == 'experiment'
          ? 'Only proposals within the explicit experiment boundary may continue under conduct authority.'
          : cont.authority == 'manual'
          ? 'Automation is enabled with manual authority; an exact proposal needs owner approval until a project effort or finite batch is authorized.'
          : 'Routine proposals may launch under the existing authority.',
      'review_at': cont.review['at'],
    };
  }

  String _path(String projectId) =>
      '${manager.config.stateDir}/automation/$projectId.json';

  late final SavedProposals savedProposals = SavedProposals(manager.config.stateDir);

  /// The project's saved propose_next_assignment draft as the reviewer may see it (null when none is saved): the exact
  /// arguments only while bound to this project, the continuation's own predecessor and its current review, and only
  /// while publishing them now would succeed. `ready` runs every publication check of propose_next_assignment (the
  /// same [proposeFromArguments] call, writing nothing), including the rejected-experiment guard; a refusal is
  /// reported as `not_publishable` with the exact reason the tool would give.
  Future<Map<String, Object?>?> savedProposal(String projectId) async {
    final project = manager.config.project(projectId);
    if (project == null || savedProposals.read(projectId) == null) return null;
    final head = continuation.evaluate(projectId)?.predecessor ?? lineageHead(manager, projectId);
    final view = savedProposals.view(
      project,
      head: head,
      review: head == null ? null : completions?.reviewOf(head),
      active: manager.activeFor(projectId) != null,
      planned: read(projectId)['planned'] as Map?,
    );
    if (view == null || view['state'] != 'ready') return view;
    final arguments = (view['arguments'] as Map).cast<String, Object?>();
    // The rejected-experiment history the guard reads, reported whether or not the guard applies to this mode.
    final hypothesis = (arguments['hypothesis_id'] as String?)?.trim().toLowerCase();
    final promptSha = sha256.convert(utf8.encode('${arguments['assignment']}'.trim())).toString();
    final rejected = [
      for (final r in _rejectedExperiments(projectId, head?.id))
        {'execution_id': r.execution.id, 'hypothesis_id': r.disposition['hypothesis_id']},
    ];
    final history = {
      'hypothesis_id': hypothesis,
      'rejected_experiments': rejected,
      'guard': rejectedHypothesisBlock(projectId, head?.id, hypothesis, promptSha,
          continuationKind: arguments['continuation_kind'] as String?),
    };
    try {
      final checked = await proposeFromArguments(project, arguments, check: true);
      return {...view, 'publication_check': checked, 'rejected_experiment_history': history};
    } on ToolError catch (e) {
      return {
        ...{...view}..remove('arguments')..remove('instruction'),
        'state': 'not_publishable',
        'reason': 'propose_next_assignment would refuse these saved arguments: ${e.message}',
        'rejected_experiment_history': history,
        'note': 'The saved arguments are withheld; nothing was published or approved. Save corrected arguments with bridge_server saved-proposal save.',
      };
    }
  }

  Map<String, Object?> read(String projectId) {
    final project = manager.config.project(projectId);
    if (project == null) {
      // Never derive a state path from an unregistered id; fail closed.
      return {
        'state': 'stopped',
        'reason': 'Project "$projectId" is not configured.',
      };
    }
    final f = File(_path(projectId));
    if (f.existsSync()) {
      try {
        return (decodeJsonFile(f.path) as Map).cast<String, Object?>();
      } catch (_) {
        // A corrupt control file fails closed: treated as stopped.
        return {
          'state': 'stopped',
          'reason':
              'The automation control file is unreadable; resume to repair it.',
        };
      }
    }
    // No persisted state yet: the project's configured initial state (a
    // newly registered project can start stopped until the owner enables
    // it). A persisted state always wins over this default.
    return {
      'state': project.initialAutomationState,
      if (project.initialAutomationState != 'enabled')
        'reason':
            'Registered with automation ${project.initialAutomationState}; '
            'resume it when ready.',
    };
  }

  /// Synchronous, atomic write (temp file + rename).
  void _write(String projectId, Map<String, Object?> s) {
    if (manager.config.project(projectId) == null) {
      throw ToolError('Unknown project "$projectId".');
    }
    // A damaged control file reads as stopped (fail closed). Replacing it is the explicit repair (resume); the
    // damaged bytes are preserved beside it first (`readStateJson` keeps a copy).
    readStateJson(_path(projectId));
    writeAtomic(_path(projectId), const JsonEncoder.withIndent(' ').convert(s));
    if (!_changes.isClosed) _changes.add(projectId);
  }

  /// One read-modify-write of the control record under the cross-process lock, so the server, the CLI and the
  /// reconciler cannot lose each other's updates. [change] must be synchronous and short, and returns the record to
  /// write (null: write nothing). Never call this while already holding the project's lock.
  Map<String, Object?> _mutate(
    String projectId,
    Map<String, Object?>? Function(Map<String, Object?> current) change,
  ) => StateLock.run('${_path(projectId)}.lock', () {
    final current = read(projectId);
    final next = change(current);
    if (next == null) return current;
    _write(projectId, next);
    return next;
  });

  /// [_mutate] for the sibling request queue ([RequestQueue]); the same project lock and atomic write.
  Map<String, Object?> mutateState(
    String projectId,
    Map<String, Object?>? Function(Map<String, Object?> current) change,
  ) => _mutate(projectId, change);

  /// The owner's waiting requests (additive `queue` list of the control record).
  late final RequestQueue requests = RequestQueue(this);

  String stateOf(String projectId) => '${read(projectId)['state']}';

  /// The shared continuation decision (see [ContinuationPolicy]).
  ContinuationPolicy get continuation => ContinuationPolicy(
    manager,
    automation: this,
    batches: batches,
    autonomy: autonomy,
    recordOf: (e) => completions?.read(e),
  );

  /// Why nothing new may start for [projectId], or null. Installed as the
  /// execution manager's launch gate.
  String? blocker(String projectId) {
    final s = read(projectId);
    switch (s['state']) {
      case 'paused':
        return 'Automation for $projectId is PAUSED (${s['by']}, ${s['at']}). '
            'No new Claude Code task starts until the user explicitly resumes.';
      case 'stopped':
        return 'Automation for $projectId is STOPPED (${s['by']}, ${s['at']}). '
            'No new Claude Code task starts until the user explicitly resumes '
            'or starts a new batch.';
    }
    return null;
  }

  /// Prompts of executions cancelled by Stop: never relaunched without a
  /// deliberate repeat after a resume.
  bool wasCancelled(String projectId, String promptSha) =>
      ((read(projectId)['cancelled_prompts'] as List?) ?? const []).contains(
        promptSha,
      );

  Map<String, Object?> pause(
    String projectId, {
    required String by,
    String? reason,
  }) {
    final next = _mutate(projectId, (s) {
      if (s['state'] == 'stopped') return null; // Stop is stronger; keep it.
      return {
        ...s,
        'state': 'paused',
        'by': by,
        'at': DateTime.now().toUtc().toIso8601String(),
        'reason': ?reason,
      };
    });
    if (next['state'] == 'paused') {
      log('Automation for $projectId paused by $by.');
    }
    return next;
  }

  /// Stops autonomous continuation for the project. Only the automation
  /// state changes (synchronously, so nothing can be launched after this
  /// call begins). The running Claude Code execution is NOT touched: it
  /// finishes normally, its completion event, evidence and independent
  /// review proceed, and no successor launches until an explicit Resume. A
  /// queued assignment is held, never cancelled. Cancelling a particular
  /// execution is a separate act ([cancelExecution]). Repeated calls are
  /// idempotent and keep the first stop's actor and time.
  Future<Map<String, Object?>> stop(
    String projectId, {
    required String by,
    String? reason,
  }) async {
    final active = manager.activeFor(projectId);
    var already = false;
    final next = _mutate(projectId, (s) {
      if (s['state'] == 'stopped') {
        already = true;
        return null;
      }
      final n = {
        ...s,
        'state': 'stopped',
        'by': by,
        'at': DateTime.now().toUtc().toIso8601String(),
        'reason': ?reason,
        'stopped_while_running': active?.id,
      };
      if (active == null) n.remove('stopped_while_running');
      return n;
    });
    if (already) {
      return {...next, 'active_execution': active?.id, 'already_stopped': true};
    }
    log('Automation for $projectId STOPPED by $by (execution untouched).');
    return {...next, 'active_execution': active?.id};
  }

  /// Cancels exactly one execution on the owner's explicit request. The
  /// automation state is never changed here. The actor, target, time and
  /// reason are recorded before the process is touched, so a launch or a
  /// delayed event can never treat this work as restartable. Recovery of
  /// cancelled work needs the owner's recovery authorization.
  Future<Execution> cancelExecution(
    String executionId, {
    required String by,
    String? reason,
    String? projectId,
  }) async {
    final e = manager.get(executionId);
    if (e == null) throw ToolError('Unknown execution "$executionId".');
    if (projectId != null && projectId != e.projectId) {
      throw ToolError(
        'Execution "$executionId" belongs to project "${e.projectId}", not '
        '"$projectId". Nothing was cancelled.',
      );
    }
    if (!isActive(e.state)) return e; // Idempotent: already finished.
    if (e.cancelRequested) {
      return manager.stop(
        e.id,
      ); // Join the first cancellation; keep its audit identity.
    }
    final record = <String, Object?>{
      'by': by,
      'target': e.id,
      'at': DateTime.now().toUtc().toIso8601String(),
      'reason': _clip(redact(reason ?? 'Stopped by the owner.'), 500),
    };
    _mutate(e.projectId, (s) {
      final cancelled = {
        ...((s['cancelled_prompts'] as List?) ?? const []).cast<String>(),
        e.promptSha256,
      }.toList();
      return {
        ...s,
        'cancelled_prompts': cancelled,
        'cancelled_execution': e.id,
        'owner_cancellations': [
          ...((s['owner_cancellations'] as List?) ?? const []),
          record,
        ],
      };
    });
    log('Execution ${e.id} cancelled by $by (automation unchanged).');
    return manager.stop(e.id, cancellation: record);
  }

  /// Re-enables work after an explicit user request and reports what is
  /// waiting. Never starts or restarts anything.
  Future<Map<String, Object?>> resume(
    String projectId, {
    required String by,
    required String userRequest,
  }) async {
    late Map<String, Object?> before;
    _mutate(projectId, (b) {
      before = b;
      return {
        ...b,
        'state': 'enabled',
        'by': by,
        'at': DateTime.now().toUtc().toIso8601String(),
        'resumed_from': b['state'],
        'user_request': _clip(redact(userRequest), 300),
      }..remove('reason');
    });
    log('Automation for $projectId resumed by $by.');
    // Queued assignments held while paused/stopped were already accepted;
    // they re-check the gate and run. Nothing else is started here.
    final held = manager.heldFor(projectId).map((e) => e.id).toList();
    manager.releaseHeld(projectId);
    final active = manager.activeFor(projectId);
    final awaiting = completions?.awaitingReview(projectId) ?? const [];
    final latest = lineageHead(manager, projectId);
    final latestErrors = latest == null
        ? null
        : (completions?.read(latest)?['errors'] as Map?);
    final batch = batches?.read(projectId);
    return {
      'project': projectId,
      'state': 'enabled',
      'resumed_from': before['state'],
      'started_anything': false,
      'released_held_executions': held,
      'checks': {
        'active_execution': active?.id,
        'awaiting_review': [for (final a in awaiting) a['execution_id']],
        'latest_execution': latest == null
            ? null
            : {
                'id': latest.id,
                'state': latest.lifecycle,
                'errors': latestErrors,
              },
        'batch': batch == null
            ? 'none'
            : '${batch.status}${batch.stopReason == null ? '' : ': ${batch.stopReason}'}',
        'cancelled_assignment': before['cancelled_execution'] == null
            ? null
            : '${before['cancelled_execution']} was cancelled by the owner '
                  '(Stop Execution) and will not be restarted automatically; '
                  'recovery needs their explicit authorization.',
        // What may follow now: resuming never lifts a cancellation, a
        // pending review or a user decision.
        'continuation': continuation.evaluate(projectId)?.toJson(),
      },
      'note':
          'Resume only re-enables work and releases already-accepted queued tasks. A stopped or completed batch stays '
          'ended; the user approves a new one with ./bridge batch start. '
          'An execution the owner cancelled continues only after their '
          'explicit recovery authorization '
          '(authorize_cancelled_execution_recovery).',
    };
  }

  // ------------------------------------------------------ planned prompts

  /// A model cannot erase an owner's required approval/rejection by changing
  /// only metadata or briefly publishing another proposal. A fresh exact
  /// owner approval remains possible; nothing is permanently abandoned.
  bool _requiresOwnerApproval(
    Map<String, Object?> state,
    String sha,
    String? follows,
  ) =>
      follows != null &&
      [
        state['planned'],
        ...((state['proposal_history'] as List?) ?? const []),
      ].whereType<Map>().any(
        (p) =>
            p['sha256'] == sha &&
            p['follows_execution_id'] == follows &&
            (p['continuation_mode'] == 'owner_approved' ||
                (p['approval'] as Map?)?['state'] == 'rejected'),
      );

  /// Rejected approaches remain diagnostic history along this effort's lineage.
  Iterable<({Execution execution, Map disposition})> _rejectedExperiments(
    String projectId,
    String? follows,
  ) sync* {
    final seen = <String>{};
    var e = follows == null ? null : manager.get(follows);
    while (e != null && e.projectId == projectId && seen.add(e.id)) {
      final record = completions?.read(e) ?? const {};
      for (final d in [
        record['review_disposition'],
        ...(record['review_disposition_history'] as List? ?? []),
      ].whereType<Map>()) {
        if (d['outcome'] == 'valid_rejected_experiment') {
          yield (execution: e, disposition: d);
        }
      }
      e = e.followsExecutionId == null
          ? null
          : manager.get(e.followsExecutionId!);
    }
  }

  String? rejectedHypothesisBlock(
    String projectId,
    String? follows,
    String? hypothesis,
    String promptSha, {
    String? continuationKind,
  }) {
    for (final rejected in _rejectedExperiments(projectId, follows)) {
      final noHypothesis = hypothesis == null || hypothesis.trim().isEmpty;
      // A correction repairs the failed checks of its predecessor and has no hypothesis of its own: it is not a new
      // attempt at the rejected one. Routine work that declares no experiment (an owner-queued request, ordinary
      // engineering) tests no hypothesis either (2026-11-23). Only the exact-assignment identity still refuses them; an
      // id equal to the rejected one is judged below.
      if (noHypothesis) {
        if (rejected.execution.promptSha256 == promptSha) {
          return 'This exact assignment was already rejected in ${rejected.execution.id}; choose a different evidence-backed approach.';
        }
        continue;
      }
      if (rejected.execution.promptSha256 == promptSha ||
          '${rejected.disposition['hypothesis_id']}'.toLowerCase() ==
              hypothesis.trim().toLowerCase()) {
        return 'This hypothesis or exact assignment was already rejected in ${rejected.execution.id}; choose a different evidence-backed approach.';
      }
    }
    return null;
  }

  /// [propose] from the exact `propose_next_assignment` arguments: the tool's own mapping, defaults and agent-selection
  /// check, shared by the tool and by saved-proposal readiness ([check] then writes nothing). Throws [ToolError] with
  /// the publication refusal.
  Future<Map<String, Object?>> proposeFromArguments(
    ProjectConfig p,
    Map<String, Object?> args, {
    bool check = false,
  }) async {
    T? arg<T>(String key) {
      final v = args[key];
      if (v == null) return null;
      if (v is T) return v as T;
      if (T == int && v is num && v == v.roundToDouble()) return v.toInt() as T?;
      throw ToolError('"$key" has the wrong type.');
    }

    final queueId = arg<String>('queue_id');
    var a = arg<String>('assignment');
    var o = arg<String>('objective');
    final c = arg<String>('acceptance_criteria');
    if (queueId != null) {
      // A waiting owner request: its saved text and title are the defaults, so nothing is retyped.
      final Map<String, Object?> queued;
      try {
        queued = requests.find(p.id, queueId);
      } on StateError catch (e) {
        throw ToolError(e.message);
      }
      if (a == null || a.trim().isEmpty) a = '${queued['text']}';
      if (o == null || o.trim().isEmpty) o = '${queued['title']}';
    }
    if (a == null || a.trim().length < 20 || o == null || o.trim().length < 5 || c == null || c.trim().length < 5) {
      throw ToolError('"assignment", "objective" and "acceptance_criteria" are required.');
    }
    final resolved = manager.agents.resolve(
      p,
      agentOverride: arg<String>(BridgeKeys.agent),
      modelOverride: arg<String>(BridgeKeys.model),
      effortOverride: arg<String>(BridgeKeys.effort),
    );
    await manager.agents.adapterFor(resolved.agent).validateSelection(p, model: resolved.model, effort: resolved.effort);
    return propose(
      p.id,
      assignment: a,
      objective: o,
      acceptanceCriteria: c,
      queueId: queueId,
      autoStart: arg<bool>('starts_automatically') ??
          ((autonomy?.enabled(p.id) ?? false) || batches?.active(p.id) != null),
      follows: arg<String>('follows_execution_id'),
      kind: arg<String>('continuation_kind'),
      correctionReason: arg<String>('correction_reason'),
      testsToRerun: arg<String>('tests_to_rerun'),
      hypothesisId: arg<String>('hypothesis_id'),
      protectedExcluded: arg<bool>('protected_operations_excluded') ?? false,
      releaseAuthorization: arg<String>('release_owner_authorization_id'),
      branch: _proposalBranch(p, await manager.gitFor(p).currentBranch()),
      agent: arg<String>(BridgeKeys.agent),
      model: arg<String>(BridgeKeys.model),
      effort: arg<String>(BridgeKeys.effort),
      milestoneNumber: arg<int>('milestone_number'),
      milestoneName: arg<String>('milestone_name'),
      scope: SavedProposals.scopeNames.any(args.containsKey) ? AssignmentScope.fromJson(args)!.toJson() : null,
      check: check,
    );
  }

  /// Publishes the next assignment before it is launched, so the user can
  /// read it (dashboard, get_automation_status) and pause or stop first.
  Map<String, Object?> propose(
    String projectId, {
    required String assignment,
    required String objective,
    required String acceptanceCriteria,
    required bool autoStart,
    Map<String, Object?>? scope,
    int? milestoneNumber,
    String? milestoneName,
    String? follows,
    String? kind,
    String? correctionReason,
    String? testsToRerun,
    String? hypothesisId,
    String? branch,
    String? agent,
    String? model,
    String? effort,
    bool protectedExcluded = false,
    // The owner authorization link to remove from this assignment text's retained scope (see the scope merge below).
    String? releaseAuthorization,
    // The owner's waiting request this proposal carries out (see [RequestQueue]); promotion is
    // committed together with the plan, under the project lock.
    String? queueId,
    // Runs every publication check and returns what would be recorded, writing nothing (no plan, no registration
    // failure, no log entry). The saved-proposal readiness uses this, so `ready` means exactly "this publishes".
    bool check = false,
  }) {
    final project = manager.config.project(projectId);
    if (project == null) throw ToolError('Unknown project "$projectId".');
    final resolvedAgent = manager.agents.resolve(
      project,
      agentOverride: agent,
      modelOverride: model,
      effortOverride: effort,
    );
    // Validate agent/model/effort synchronously before freezing into the proposal.
    final adapter = manager.agents.adapterFor(resolvedAgent.agent);
    if (resolvedAgent.agent == AgentIds.claude) {
      if (!ClaudeSettings.isValidModelName(resolvedAgent.model)) {
        throw ToolError('Invalid Claude model "${resolvedAgent.model}".');
      }
      if (resolvedAgent.model != null &&
          project.claude.configuredModels.isNotEmpty &&
          !project.claude.configuredModels.contains(resolvedAgent.model)) {
        throw ToolError(
          'Model "${resolvedAgent.model}" is not available for agent "claude". Available models: ${project.claude.configuredModels.join(', ')}.',
        );
      }
      if (resolvedAgent.effort != null &&
          !allowedClaudeEfforts.contains(resolvedAgent.effort)) {
        throw ToolError(
          'Invalid Claude effort "${resolvedAgent.effort}". Allowed: ${allowedClaudeEfforts.join(', ')}.',
        );
      }
    } else if (resolvedAgent.agent == AgentIds.agy) {
      if (!AgySettings.isValidModelName(resolvedAgent.model)) {
        throw ToolError('Invalid AGY model "${resolvedAgent.model}".');
      }
      if (adapter is AgyAgentAdapter) {
        final known = [for (final m in adapter.cachedModels(project)) m.id];
        if (resolvedAgent.model != null &&
            known.isNotEmpty &&
            !known.contains(resolvedAgent.model)) {
          throw ToolError(
            'Model "${resolvedAgent.model}" is not available for agent "agy". Available models: ${known.join(', ')}.',
          );
        }
      }
      if (effort != null && effort.trim().isNotEmpty) {
        throw ToolError(
          'AGY encodes thinking level in the model ID (for example -low, -medium, -high) and does not accept a separate effort override.',
        );
      }
    } else {
      if (!ClaudeSettings.isValidModelName(resolvedAgent.model)) {
        throw ToolError(
          'Invalid model "${resolvedAgent.model}" for agent "${resolvedAgent.agent}".',
        );
      }
    }
    final targetProblem = assignmentTargetProblem(assignment, project);
    if (targetProblem != null) throw ToolError(targetProblem);
    final cont = continuation.evaluate(projectId);
    final predecessor = follows == null
        ? cont?.predecessor
        : manager.get(follows);
    if (follows != null &&
        (predecessor == null || predecessor.projectId != projectId)) {
      throw ToolError('The predecessor must belong to $projectId.');
    }
    if (cont?.successor != null && cont?.predecessor.id == predecessor?.id) {
      throw ToolError(
        'The next cycle after ${predecessor!.id} was already started as ${cont!.successor!.id}.',
      );
    }
    if (predecessor != null &&
        (cont?.predecessor.id != predecessor.id ||
            !cont!.reviewed ||
            manager.activeFor(projectId) != null ||
            cont.successor != null)) {
      throw ToolError(
        'Propose only after the latest finalized independent review, with no active execution or successor.',
      );
    }
    final continuationKind = kind ?? cont?.kind ?? 'next';
    if (!{'next', 'correction'}.contains(continuationKind)) {
      throw ToolError('continuation_kind must be "next" or "correction".');
    }
    final isRedirection = predecessor != null && continuationKind != cont?.kind;
    if (isRedirection) {
      // Transitioning away from a verified review is an owner redirection;
      // it cannot run autonomously without explicit owner approval.
      autoStart = false;
    }
    final findings = [
      if (cont?.review['note'] case final String note) note,
      for (final issue in (cont?.review['open_issues'] as List?) ?? const [])
        '$issue',
    ].where((s) => s.trim().isNotEmpty).join('\n');
    final reason = correctionReason ?? cont?.evidenceConflict ?? findings;
    if (continuationKind == 'correction' && reason.trim().length < 20) {
      throw ToolError(
        'A correction proposal needs the exact verified correction_reason (at least 20 characters).',
      );
    }
    final identity = predecessor == null
        ? null
        : MilestoneIdentity.of(predecessor, manager.get);
    final promptSha = sha256.convert(utf8.encode(assignment.trim())).toString();
    final priorControl = read(projectId);
    if (_requiresOwnerApproval(priorControl, promptSha, predecessor?.id)) {
      autoStart = false;
    }
    hypothesisId = hypothesisId?.trim().toLowerCase();
    // Routine work after a rejected experiment (an owner-queued request, a correction, any proposal that declares no
    // experiment) needs no invented identity: the Bridge records a unique one of its own, derived from the exact
    // proposal (so a retry of the same proposal keeps it). An experiment must still name its own hypothesis, and a
    // rejected hypothesis id named again is still refused ([rejectedHypothesisBlock]).
    var hypothesisGenerated = false;
    if ((hypothesisId == null || hypothesisId.isEmpty) &&
        _rejectedExperiments(projectId, predecessor?.id).isNotEmpty) {
      hypothesisId =
          'auto-${sha256.convert(utf8.encode(jsonEncode([projectId, predecessor?.id, promptSha, continuationKind, queueId]))).toString().substring(0, 20)}';
      hypothesisGenerated = true;
    }
    if (autoStart) {
      if (predecessor != null &&
          validRejectedExperiment(
            predecessor,
            completions?.read(predecessor) ?? const {},
          ) &&
          (hypothesisId == null || hypothesisId.isEmpty)) {
        throw ToolError(
          'An autonomous next milestone after a rejected experiment needs a different hypothesis_id and a complete durable proposal.',
        );
      }
      final rejected = rejectedHypothesisBlock(
        projectId,
        predecessor?.id,
        hypothesisId,
        promptSha,
        continuationKind: continuationKind,
      );
      if (rejected != null) throw ToolError(rejected);
    }
    final priorScope = (priorControl['plan_scopes'] as Map?)?[promptSha];
    // Authority linkage. The scope retained for this exact text is restated by
    // every republication: omitting owner_authorization_id (or sending null) keeps its link, naming another replaces it,
    // and only release_owner_authorization_id with the exact linked id removes it, and only from routine work.
    releaseAuthorization = releaseAuthorization?.trim();
    String? released;
    if (releaseAuthorization != null && releaseAuthorization.isNotEmpty) {
      if (scope?['owner_authorization_id'] != null) {
        throw ToolError(
          'Name either owner_authorization_id (a replacement link) or release_owner_authorization_id (its removal), not both. Nothing was published.',
        );
      }
      final linked = priorScope is Map ? priorScope['owner_authorization_id'] : null;
      final current = priorControl['planned'] as Map?;
      final alreadyReleased =
          linked == null &&
          current?['sha256'] == promptSha &&
          current?['follows_execution_id'] == predecessor?.id &&
          current?['released_owner_authorization_id'] == releaseAuthorization;
      if (linked != releaseAuthorization && !alreadyReleased) {
        throw ToolError(
          'release_owner_authorization_id "$releaseAuthorization" is not the authorization this assignment text is linked to '
          '(${linked == null ? 'it names none' : 'it names "$linked"'}). Nothing was published.',
        );
      }
      released = releaseAuthorization;
    }
    if (priorScope is Map) {
      final retained = priorScope.cast<String, Object?>();
      // A new authenticated grant may replace an old grant reference;
      // operations, target and decision dependencies cannot be erased by
      // republishing the identical prompt as routine work.
      final previous = {...retained};
      if (scope?['owner_authorization_id'] != null || released != null) {
        previous.remove('owner_authorization_id');
      }
      if (scope?['protected_target'] != null) {
        previous.remove('protected_target');
      }
      if (scope?['depends_on_decisions'] != null) {
        previous.remove('depends_on_decisions');
        if (previous['independent_of_decisions'] is List) {
          final newDeps = (scope!['depends_on_decisions'] as List).toSet();
          previous['independent_of_decisions'] =
              (previous['independent_of_decisions'] as List)
                  .where((d) => !newDeps.contains(d))
                  .toList();
        }
      }
      if (scope?['independent_of_decisions'] != null) {
        previous.remove('independent_of_decisions');
        if (previous['depends_on_decisions'] is List) {
          final newIndeps = (scope!['independent_of_decisions'] as List)
              .toSet();
          previous['depends_on_decisions'] =
              (previous['depends_on_decisions'] as List)
                  .where((d) => !newIndeps.contains(d))
                  .toList();
        }
      }
      try {
        final prevScope = AssignmentScope.fromJson(previous);
        final newScope = AssignmentScope.fromJson(scope ?? const {});
        if (prevScope != null) {
          scope =
              (newScope == null
                      ? prevScope
                      : AssignmentScope.merge(prevScope, newScope))
                  .toJson();
        }
      } on ArgumentError catch (e) {
        throw ToolError('${e.message}');
      }
    }
    if (released != null) {
      // Never silently remove an authorization protected work needs: the release applies only when nothing protected
      // remains declared for this text, after its retained declaration is restated.
      final after = AssignmentScope.fromJson(scope ?? const {});
      final ops = after?.protectedOperations ?? const <String>{};
      if (ops.isNotEmpty) {
        throw ToolError(
          'Owner authorization $released cannot be released: this assignment declares '
          'protected operations ${(ops.toList()..sort()).join(', ')}, which need it. '
          'Protected work keeps its exact authorization; publish routine work as its own assignment text. Nothing was published.',
        );
      }
    }
    Map<String, Object?>? queuedLink;
    if (queueId != null) {
      final Map<String, Object?> queued;
      try {
        queued = requests.find(projectId, queueId);
      } on StateError catch (e) {
        throw ToolError(e.message);
      }
      if (!assignment.contains('${queued['text']}')) {
        throw ToolError(
          'The assignment must contain the saved request text exactly as the owner wrote it; do not ask the owner to retype it.',
        );
      }
      if (continuationKind != 'next') {
        throw ToolError('A queued request is a next assignment; a correction goes first and is proposed on its own.');
      }
      queuedLink = {
        'queue_id': queueId,
        'request_sha256': queued['proposal_sha256'],
        'attempt': requests.attemptFor(projectId, queueId),
      };
    }
    final payload = <String, Object?>{
      'project': projectId,
      'workspace': project.path,
      'follows_execution_id': predecessor?.id,
      'review_outcome': cont?.reviewOutcome,
      'review_at': cont?.review['at'],
      if (predecessor != null)
        'review_evidence_identity': Execution.reviewEvidenceIdentity(
          completions?.read(predecessor) ?? const {},
        ),
      'continuation_kind': continuationKind,
      'queued_request': ?queuedLink,
      if (isRedirection) ...{
        'is_redirection': true,
        'redirected_from': predecessor.id,
      },
      'hypothesis_id': ?hypothesisId,
      if (hypothesisGenerated) 'hypothesis_id_generated': true,
      'continuation_mode': autoStart
          ? 'autonomous'
          : 'owner_approved',
      if (autoStart && batches?.active(projectId) == null)
        'development_effort_id':
            (autonomy?.read(projectId)['development_effort'] as Map?)?['id'],
      'protected_operations_excluded': protectedExcluded,
      // Part of the identity: a release is a distinct proposal, and repeating it returns that proposal.
      'released_owner_authorization_id': ?released,
      'objective': objective.trim(),
      'acceptance_criteria': acceptanceCriteria.trim(),
      'assignment': assignment.trim(),
      'scope': scope ?? const <String, Object?>{},
      'milestone_number': continuationKind == 'correction'
          ? identity?.number
          : milestoneNumber,
      'milestone_name': continuationKind == 'correction'
          ? identity?.name
          : milestoneName?.trim(),
      'correction_reason': continuationKind == 'correction' ? reason : null,
      'tests_to_rerun': testsToRerun,
      'branch': branch ?? _proposalBranch(project),
      BridgeKeys.agent: resolvedAgent.agent,
      BridgeKeys.model: resolvedAgent.model,
      BridgeKeys.effort: resolvedAgent.effort,
      if (agent != null && agent.trim().isNotEmpty)
        'agent_override': resolvedAgent.agent,
      if (model != null && model.trim().isNotEmpty)
        'model_override': resolvedAgent.model,
      if (effort != null && effort.trim().isNotEmpty)
        'effort_override': resolvedAgent.effort,
    };
    final id = 'proposal_${sha256.convert(utf8.encode(jsonEncode(payload)))}';
    if (check) {
      if (queueId != null) {
        try {
          requests.promoteInState(projectId, jsonDecode(jsonEncode(read(projectId))) as Map<String, Object?>, queueId, proposalId: id, planSha: promptSha);
        } on StateError catch (e) {
          throw ToolError(e.message);
        }
      }
      return {
        'check': 'passed',
        'proposal_id': id,
        'continuation_mode': payload['continuation_mode'],
        'starts_automatically': autoStart && (batches?.active(projectId) != null || (autonomy?.enabled(projectId) ?? false)),
        'hypothesis_id': hypothesisId,
        'sha256': promptSha,
        'branch_rule': ?branchRulePreview(project, assignment),
      };
    }
    return StateLock.run('${_path(projectId)}.lock', () {
      final s = read(projectId);
      final old = s['planned'] as Map?;
      if (old?['proposal_id'] == id) return old!.cast<String, Object?>();
      // A queued request never replaces a plan, and is promoted in the same write as its plan.
      List<Map<String, Object?>>? promotedQueue;
      if (queueId != null) {
        try {
          promotedQueue = requests.promoteInState(projectId, s, queueId, proposalId: id, planSha: promptSha);
        } on StateError catch (e) {
          throw ToolError(e.message);
        }
      }
      final b = batches?.active(projectId);
      final planned = {
        ...payload,
        'proposal_id': id,
        'approval': {'state': 'pending'},
        'status': 'planned',
        'at': DateTime.now().toUtc().toIso8601String(),
        'sha256': promptSha,
        'chars': assignment.trim().length,
        'cycle': b == null ? null : '${b.cycles.length + 1} of ${b.maxCycles}',
        'starts_automatically':
            autoStart && (b != null || (autonomy?.enabled(projectId) ?? false)),
        // Its declared protected operations and decision dependencies.
        'scope': ?scope,
        // The launch preview of the branch rule (not part of the proposal identity).
        'branch_rule': ?branchRulePreview(project, assignment),
      };
      // An edit of a plan the owner approved keeps that approval when it
      // grows no scope: same predecessor, review and kind, protected
      // operations within the approved ones and the same target. Anything
      // more needs the owner again.
      final carried = _carriedApproval(projectId, old, planned, id);
      if (carried != null) planned['approval'] = carried;
      if (released != null) {
        // The replaced proposal stays in proposal_history as published; the grant itself is untouched.
        planned['authority_release'] = {
          'released_owner_authorization_id': released,
          'replaces_proposal_id': old?['proposal_id'],
          'at': planned['at'],
          'basis':
              'The proposer released an authorization link that covered nothing in this assignment (no protected '
              'operation declared); it is evaluated under standing routine authority.',
        };
      }
      // Every plan's declaration is kept by its text's sha256, so launching
      // an earlier plan's text later keeps its protected declaration.
      final scopes = {
        ...((s['plan_scopes'] as Map?) ?? const {}),
        planned['sha256']: ?scope,
      };
      _write(projectId, {
        ...s,
        'planned': planned,
        'plan_scopes': scopes,
        'proposal_history': [
          ...((s['proposal_history'] as List?) ?? const []),
          ?old,
        ],
        'queue': ?promotedQueue,
      });
      return planned;
    });
  }

  /// The owner's approval of [old], restated for its edited replacement
  /// [next] (proposal [id]), or null when it does not carry: [old] was not
  /// an approved, unstarted plan, or the edit changes the predecessor,
  /// review or kind, adds a protected operation or changes the target. Its
  /// exact-plan authorizations are carried with it ([OwnerAuthorizations.carryPlan]);
  /// a decision grant is re-verified for the new text by the reconciler.
  Map<String, Object?>? _carriedApproval(
    String projectId,
    Map? old,
    Map<String, Object?> next,
    String id,
  ) {
    final approval = old?['approval'] as Map?;
    if (old == null ||
        old['status'] != 'planned' ||
        old['execution_id'] != null ||
        approval?['state'] != 'approved' ||
        old['follows_execution_id'] != next['follows_execution_id'] ||
        old['review_at'] != next['review_at'] ||
        old['continuation_kind'] != next['continuation_kind']) {
      return null;
    }
    // What gates the plan besides its protected scope (decision
    // dependencies and independence, the named authorization) must be
    // unchanged: changing them can lift a gate.
    Map gates(Map p) => {
      'scope': {
        ...((p['scope'] as Map?) ?? const {}),
      }..removeWhere((k, _) => k == 'protected_operations' || k == 'protected_target'),
      'evaluation': p['evaluation'],
      'experiment_plan': p['experiment_plan'],
      'hypothesis_id': p['hypothesis_id'],
    };
    if (canonicalSha256(gates(old)) !=
        canonicalSha256(gates(next))) {
      return null;
    }
    final before = AssignmentScope.fromJson(old['scope']);
    final after = AssignmentScope.fromJson(next['scope']);
    final ops = after?.protectedOperations ?? const <String>{};
    if (!(before?.protectedOperations ?? const <String>{}).containsAll(ops)) {
      return null;
    }
    if (ops.isNotEmpty) {
      if (!sameTarget(
        after?.target == null ? null : normalizeScope(after!.target!),
        before?.target == null ? null : normalizeScope(before!.target!),
      )) {
        return null;
      }
      OwnerAuthorizations(manager).carryPlan(
        projectId,
        fromSha: '${old['sha256']}',
        toSha: '${next['sha256']}',
        proposalId: id,
        follows: next['follows_execution_id'] as String?,
        operations: ops,
        target: after?.target,
      );
    }
    return {
      ...approval!.cast<String, Object?>(),
      'proposal_id': id,
      'request_version': null,
      'carried_from': old['proposal_id'],
      'carried_at': DateTime.now().toUtc().toIso8601String(),
      'basis':
          'The owner\'s approval of ${old['proposal_id']} carried to this edit: same predecessor and review, no added protected operation or target.',
    };
  }

  /// The owner withdraws a planned assignment that has not started, approved
  /// or not: it becomes `withdrawn` and can never launch (every launch path
  /// requires `planned`). Its recorded approval is kept as it was, and no
  /// decision, authorization or execution is touched; the reviewer's next
  /// proposal replaces it as usual.
  Map<String, Object?> withdrawProposal(
    String projectId,
    String id, {
    required String userRequest,
    required Map<String, Object?> caller,
    String? requestVersion,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    if (userRequest.trim().length < 10) {
      throw ToolError('An explicit owner withdrawal and user_request are required.');
    }
    return StateLock.run('${_path(projectId)}.lock', () {
      final s = read(projectId);
      final plan = (s['planned'] as Map?)?.cast<String, Object?>();
      if (plan == null || plan['proposal_id'] != id) {
        throw ToolError(
          'The proposal changed or belongs to another project; inspect it again.',
        );
      }
      if (plan['status'] == 'withdrawn') return plan;
      if (plan['status'] != 'planned' ||
          plan['execution_id'] != null ||
          manager.activeFor(projectId) != null) {
        throw ToolError(
          'Only a planned assignment that has not started can be withdrawn.',
        );
      }
      final updated = {
        ...plan,
        'status': 'withdrawn',
        'withdrawal': {
          'at': DateTime.now().toUtc().toIso8601String(),
          'origin': who,
          'user_request': userRequest.trim(),
          'proposal_id': id,
          'request_version': ?requestVersion,
        },
      };
      _write(projectId, {...s, 'planned': updated});
      log('Planned assignment $id of $projectId withdrawn by the owner.');
      return updated;
    });
  }

  /// An exact proposal approval permits one launch; protected operations
  /// still need their separate authorization. Identity comes from the
  /// authenticated surface, never from proposal text.
  Map<String, Object?> decideProposal(
    String projectId,
    String id, {
    required String outcome,
    required String userRequest,
    required Map<String, Object?> caller,
    String? requestVersion,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    if (!{'approve', 'reject'}.contains(outcome) ||
        userRequest.trim().length < 10) {
      throw ToolError(
        'An explicit owner approve/reject action and user_request are required.',
      );
    }
    return StateLock.run('${_path(projectId)}.lock', () {
      final s = read(projectId);
      final plan = (s['planned'] as Map?)?.cast<String, Object?>();
      if (plan == null || plan['proposal_id'] != id) {
        throw ToolError(
          'The proposal changed or belongs to another project; inspect it again.',
        );
      }
      final prior = plan['approval'] as Map?;
      final state = outcome == 'approve' ? 'approved' : 'rejected';
      if (prior?['state'] == state) return plan;
      if (prior?['state'] != 'pending' || plan['status'] != 'planned') {
        throw ToolError('This proposal was already decided or superseded.');
      }
      final cont = continuation.evaluate(projectId);
      if (plan['follows_execution_id'] == null ||
          cont?.predecessor.id != plan['follows_execution_id'] ||
          cont?.review['at'] != plan['review_at'] ||
          cont?.reviewed != true ||
          cont?.successor != null) {
        throw ToolError(
          'The proposal predecessor or review is no longer current.',
        );
      }
      final updated = {
        ...plan,
        'approval': {
          'state': state,
          'at': DateTime.now().toUtc().toIso8601String(),
          'origin': who,
          'user_request': userRequest.trim(),
          'proposal_id': id,
          'request_version': ?requestVersion,
        },
      };
      _write(projectId, {...s, 'planned': updated});
      return updated;
    });
  }

  /// The exact stored request, with no prompt reconstruction by the owner.
  Map<String, Object?> proposalArguments(String projectId, String id) {
    final plan = read(projectId)['planned'] as Map?;
    if (plan == null || plan['proposal_id'] != id) {
      throw ToolError('Unknown or superseded proposal for $projectId.');
    }
    return {
      'project': projectId,
      'proposal_id': id,
      for (final key in [
        'assignment',
        'objective',
        'acceptance_criteria',
        'follows_execution_id',
        'continuation_kind',
        'milestone_number',
        'milestone_name',
        'correction_reason',
        'tests_to_rerun',
        'hypothesis_id',
      ])
        // A Bridge-generated hypothesis id is the plan's own record, not a launch field the caller must repeat.
        if (plan[key] != null && !(key == 'hypothesis_id' && plan['hypothesis_id_generated'] == true)) key: plan[key],
      if (plan['agent_override'] != null)
        BridgeKeys.agent: plan['agent_override'],
      if (plan['model_override'] != null)
        BridgeKeys.model: plan['model_override'],
      if (plan['effort_override'] != null)
        BridgeKeys.effort: plan['effort_override'],
      ...((plan['scope'] as Map?)?.cast<String, Object?>() ?? const {}),
      'shown_to_user': true,
      'protected_operations_excluded':
          plan['protected_operations_excluded'] == true,
    };
  }

  /// A proposal is permanently bound to its reviewed predecessor and exact
  /// launch fields. Called after async evidence reads, immediately before
  /// the synchronous execution reservation.
  ///
  /// [verificationOnly] is set by the Bridge itself, never from arguments, for
  /// a saved evidence follow-up whose exact Bridge-written assignment it has
  /// verified (request_evidence_followup): re-running an original's recorded
  /// commands tests no hypothesis, so the rejected-experiment rule (a new
  /// hypothesis in a durable proposal) does not apply to it. Every other gate
  /// here and in run_claude_task still does.
  void checkProposalLaunch(
    String projectId,
    Map<String, Object?> args,
    String? follows, {
    required bool autonomous,
    bool verificationOnly = false,
  }) {
    final state = read(projectId);
    final plan = state['planned'] as Map?;
    final sha = sha256
        .convert(utf8.encode('${args['assignment'] ?? ''}'.trim()))
        .toString();
    if (_requiresOwnerApproval(state, sha, follows) &&
        (plan?['sha256'] != sha ||
            plan?['follows_execution_id'] != follows ||
            (plan?['approval'] as Map?)?['state'] != 'approved')) {
      throw ToolError(
        'This assignment and predecessor require fresh exact owner approval; republishing cannot erase that decision.',
      );
    }
    final hasRejectedHistory = _rejectedExperiments(
      projectId,
      follows,
    ).isNotEmpty;
    final ownerApproved =
        plan?['continuation_mode'] == 'owner_approved' &&
        (plan?['approval'] as Map?)?['state'] == 'approved' &&
        plan?['sha256'] == sha &&
        plan?['follows_execution_id'] == follows;
    if (autonomous && !ownerApproved && !verificationOnly) {
      final rejected = rejectedHypothesisBlock(
        projectId,
        follows,
        plan?['hypothesis_id'] as String?,
        sha,
        continuationKind: plan?['continuation_kind'] as String?,
      );
      if (rejected != null) throw ToolError(rejected);
      if (_rejectedExperiments(projectId, follows).isNotEmpty &&
          (plan?['proposal_id'] == null ||
              plan?['sha256'] != sha ||
              plan?['follows_execution_id'] != follows ||
              '${plan?['hypothesis_id'] ?? ''}'.trim().isEmpty)) {
        throw ToolError(
          'After a rejected experiment, automatic work requires a complete current durable proposal with a different hypothesis_id.',
        );
      }
    }
    if (plan == null ||
        plan['proposal_id'] == null ||
        (args['proposal_id'] == null &&
            plan['follows_execution_id'] != follows)) {
      if (args['proposal_id'] != null) {
        throw ToolError('Unknown or superseded proposal.');
      }
      if (!autonomous && follows != null) {
        throw ToolError(
          'Owner-approved continuation requires propose_next_assignment and submit_assignment_decision.',
        );
      }
      return;
    }
    // Older autonomous clients still send full assignments directly. Their
    // explicit project authority permits fresh routine work; it does not
    // use an owner proposal approval. The existing scope, review, pause,
    // cancellation and successor gates below _run remain mandatory.
    if (autonomous &&
        args['proposal_id'] == null &&
        plan['continuation_mode'] == 'autonomous' &&
        !hasRejectedHistory &&
        (plan['approval'] as Map?)?['state'] == 'pending') {
      return;
    }
    if (plan['continuation_mode'] == 'autonomous' &&
        plan['development_effort_id'] !=
            (autonomy?.read(projectId)['development_effort'] as Map?)?['id']) {
      throw ToolError(
        'The development effort changed; publish a fresh proposal within its current scope.',
      );
    }
    final exact = proposalArguments(projectId, '${plan['proposal_id']}');
    for (final key in exact.keys.where(
      (k) =>
          k != 'proposal_id' &&
          k != 'shown_to_user' &&
          k != 'protected_operations_excluded' &&
          k != BridgeKeys.agent &&
          k != BridgeKeys.model &&
          k != BridgeKeys.effort,
    )) {
      if (jsonEncode(args[key]) != jsonEncode(exact[key])) {
        throw ToolError(
          'The proposal field "$key" changed; propose and approve the edited assignment.',
        );
      }
    }
    if (args['proposal_id'] != null &&
        args['proposal_id'] != plan['proposal_id']) {
      throw ToolError('The proposal changed; inspect it again.');
    }
    final cont = continuation.evaluate(projectId);
    final isApprovedRedirection =
        (plan['approval'] as Map?)?['state'] == 'approved' &&
        plan['continuation_kind'] != cont?.kind;
    if (plan['status'] != 'planned' ||
        plan['follows_execution_id'] != follows ||
        cont?.predecessor.id != follows ||
        cont?.reviewed != true ||
        cont?.review['at'] != plan['review_at'] ||
        (cont?.kind != plan['continuation_kind'] && !isApprovedRedirection)) {
      throw ToolError('The proposal is stale: predecessor or review changed.');
    }
    final approval = (plan['approval'] as Map?)?['state'];
    if (approval == 'rejected' ||
        ((!autonomous || plan['continuation_mode'] == 'owner_approved') &&
            approval != 'approved')) {
      throw ToolError(
        'The exact proposed assignment needs owner approval; a rejection never launches.',
      );
    }
    final project = manager.config.project(projectId)!;
    final branch = Process.runSync('git', [
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], workingDirectory: project.path);
    final expectedAgent =
        (plan[BridgeKeys.agent] as String?) ?? AgentIds.claude;
    final currentResolved = manager.agents.resolve(
      project,
      agentOverride: plan['agent_override'] as String?,
      modelOverride: plan['model_override'] as String?,
      effortOverride: plan['effort_override'] as String?,
    );
    final launchResolved = manager.agents.resolve(
      project,
      agentOverride:
          (args[BridgeKeys.agent] as String?) ??
          (plan['agent_override'] as String?),
      modelOverride:
          (args[BridgeKeys.model] as String?) ??
          (plan['model_override'] as String?),
      effortOverride:
          (args[BridgeKeys.effort] as String?) ??
          (plan['effort_override'] as String?),
    );
    if (project.path != plan['workspace'] ||
        branch.exitCode != 0 ||
        branch.stdout.toString().trim() != plan['branch'] ||
        currentResolved.agent != expectedAgent ||
        currentResolved.model != plan[BridgeKeys.model] ||
        currentResolved.effort != plan[BridgeKeys.effort] ||
        launchResolved.agent != expectedAgent ||
        launchResolved.model != plan[BridgeKeys.model] ||
        launchResolved.effort != plan[BridgeKeys.effort]) {
      throw ToolError(
        'The proposal workspace, branch, agent, model or effort changed; propose and approve it again.',
      );
    }
    final prev = manager.get(follows!);
    if (plan['continuation_kind'] == 'correction' && prev != null) {
      final repeated = autonomy?.repeatsIneffective(prev, '${plan['sha256']}');
      if (repeated != null) throw ToolError(repeated);
    }
    final isApprovedPlan = (plan['approval'] as Map?)?['state'] == 'approved';
    if (prev?.state == ExecutionState.cancelled &&
        !isApprovedPlan &&
        autonomy?.recoveries.forExecution(prev!)?['state'] != 'authorized') {
      throw ToolError(
        'Owner-cancelled work needs its separate recovery authorization.',
      );
    }
  }

  /// Marks the planned assignment launched (same text) or superseded.
  /// Marks the planned proposal [proposalId] as published by the Bridge from the owner's queued request (see
  /// `ContinuationReconciler`), so a launch that did not start is retried from the same plan. Changes nothing else.
  void markQueueStarted(String projectId, String proposalId) {
    _mutate(projectId, (s) {
      final planned = s['planned'] as Map?;
      if (planned == null || planned['proposal_id'] != proposalId || planned['queued_request'] == null) return null;
      return {
        ...s,
        'planned': {...planned, 'queue_started_by_bridge': true},
      };
    });
  }

  /// The branch a new proposal records: the checkout's branch, except that a checkout off the project's branch rule
  /// records the allowed branch, so the proposal never pins a branch the rule forbids (2026-11-24).
  String _proposalBranch(ProjectConfig project, [String? current]) {
    current ??= Process.runSync('git', [
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], workingDirectory: project.path).stdout.toString().trim();
    if (project.branchViolation(current) == null) return current;
    return allowedTarget(project) ?? current;
  }

  void noteLaunch(String projectId, Execution e) {
    _mutate(projectId, (s) {
      final planned = s['planned'] as Map?;
      if (planned == null || planned['status'] != 'planned') return null;
      return {
        ...s,
        'planned': {
          ...planned,
          'status': planned['sha256'] == e.promptSha256
              ? 'launched'
              : 'superseded',
          'execution_id': e.id,
        },
      };
    });
  }

  /// [repository]: whether the task options include the repository check
  /// (git), which only the start-task view shows; the Monitor's periodic
  /// reads leave it out.
  Map<String, Object?> status(String projectId, {bool repository = true}) {
    final s = read(projectId);
    final cont = continuation.evaluate(projectId)?.toJson();
    final active = manager.activeFor(projectId);
    final b = batches?.read(projectId);
    final project = manager.config.project(projectId);
    return {
      'project': projectId,
      'state': s['state'],
      'changed_by': s['by'],
      'changed_at': s['at'],
      'reason': s['reason'],
      if (project != null)
        BridgeKeys.agentDefaults: manager.agents.settings
            .read(project)
            .toJson(),
      'active_execution': active == null
          ? null
          : {
              'id': active.id,
              // `held` (never `queued` or `running`) for an execution that cannot start; its reason, next actor and
              // action sit in run_status, the same object list_queued_requests and propose_next_assignment carry.
              'state': runStatusOf(active, project)['state'] == 'held' ? 'held' : active.lifecycle,
              'lifecycle': active.lifecycle,
              'held_reason': active.state == ExecutionState.queued ? active.heldReason : null,
              'run_status': runStatusOf(active, project),
              BridgeKeys.agent: active.agent,
              BridgeKeys.requestedModel: active.requestedModel,
              BridgeKeys.reportedModel:
                  active.reportedModel ?? AgentIds.unverifiedModel,
            },
      'batch': b == null ? null : batches!.describe(b),
      'planned_assignment': plannedAssignmentView(
        s['planned'] as Map?,
        execution: manager.get('${(s['planned'] as Map?)?['execution_id']}'),
        continuation: cont,
        project: project,
      ),
      'request_queue': requests.view(projectId),
      'task_types': taskTypes(projectId, repository: repository),
      // Whether anything may start: "enabled" above is only the owner's
      // pause/stop control, never proof that a successor can launch.
      'continuation': cont,
      // The same reconciled post-review statement the handoff and the summary carry, naming the next actor.
      'post_review': postReviewStatus(projectId),
      'autonomous_development': autonomy?.status(projectId),
      'control': controlSummary(projectId),
    };
  }

  /// Suggested manual task relationship, using the same reviewed predecessor
  /// and continuation gates as launch. This is eligibility, not approval.
  Map<String, Object?> taskTypes(String projectId, {bool repository = true}) {
    final cont = continuation.evaluate(projectId);
    final active = manager.activeFor(projectId);
    final batch = batches?.active(projectId);
    final project = manager.config.project(projectId)!;
    final checked = repository
        ? ExternalProgress.assess(
            projectPath: project.path,
            latestFinished: cont?.predecessor,
            executionActive: active != null,
          )
        : <String, Object?>{
            'state': 'not_checked',
            'verified': false,
            'reviewed': false,
            'newer_than_latest_execution': false,
            'latest_execution_id': cont?.predecessor.id,
          };
    final repositoryAhead = checked['newer_than_latest_execution'] == true;
    final newBlock =
        blocker(projectId) ??
        (active != null
            ? 'An execution is already active for this project.'
            : batch != null && batch.cycles.isNotEmpty
            ? 'The active batch must continue its exact reviewed predecessor.'
            : null);
    final options = <Map<String, Object?>>[
      {
        'value': '',
        'label': 'Start new task',
        'allowed': newBlock == null,
        'explanation': repositoryAhead
            ? 'The repository advanced outside the Bridge. Its historical review is unchanged; start new work, or deliberately select a relationship after checking that newer work.'
            : 'Start unrelated work without continuing a previous execution.',
        'blocked_because': newBlock,
      },
    ];
    var suggested = '';
    if (cont != null &&
        cont.reviewed &&
        cont.successor == null &&
        cont.kind != null) {
      final correction = cont.kind == 'correction';
      final findings = [
        if (cont.review['note'] case final String note) note,
        for (final issue in (cont.review['open_issues'] as List?) ?? const [])
          '$issue',
        ?cont.evidenceConflict,
      ].where((s) => s.trim().isNotEmpty).toSet().join('\n');
      final value = '${cont.kind}:${cont.predecessor.id}';
      final relationshipBlock =
          cont.block?.reason ??
          (cont.predecessor.state == ExecutionState.cancelled &&
                  cont.recovery?['state'] != 'authorized'
              ? 'Owner-cancelled work needs explicit recovery authorization.'
              : null);
      final accepted = cont.review['status'] == 'reviewed';
      final allowed =
          active == null &&
          relationshipBlock == null &&
          (correction || accepted);
      options.add({
        'value': value,
        'label': correction
            ? 'Correct previous execution'
            : 'Continue previous work',
        'allowed': allowed,
        'predecessor': cont.predecessor.id,
        'kind': cont.kind,
        'review_at': cont.review['at'],
        'correction_reason': correction ? findings : null,
        'repository_advanced': repositoryAhead,
        'explanation': repositoryAhead
            ? 'Newer repository work is outside this historical review. Check that progress before deliberately continuing or correcting ${cont.predecessor.id}; the review has not been changed.'
            : correction
            ? 'The independent review requires correction of ${cont.predecessor.id}. Choose Start new task if this assignment is unrelated.'
            : validRejectedExperiment(
                cont.predecessor,
                completions?.read(cont.predecessor) ?? const {},
              )
            ? 'The experiment was validly rejected and the baseline preserved. Continue with a different evidence-backed approach.'
            : 'The previous work was accepted. Continue from ${cont.predecessor.id}, or choose Start new task for unrelated work.',
        'blocked_because':
            relationshipBlock ??
            (!correction && !accepted
                ? 'The review did not accept this work.'
                : null),
      });
      if (allowed && !repositoryAhead) suggested = value;
    }
    return {
      'suggested': suggested,
      'options': options,
      'repository': checked,
      'target': {
        'project': project.id,
        'name': project.name,
        'workspace': project.path,
        'branch': Process.runSync('git', [
          'rev-parse',
          '--abbrev-ref',
          'HEAD',
        ], workingDirectory: project.path).stdout.toString().trim(),
        BridgeKeys.agentDefaults: manager.agents.settings
            .read(project)
            .toJson(),
      },
    };
  }

  /// One read of what the owner needs, shared by the Monitor and the MCP
  /// status tools so both report the same facts: automation state,
  /// the current execution, the latest finished one, its independent review
  /// and the next action.
  Map<String, Object?> controlSummary(String projectId) {
    final s = read(projectId);
    final state = '${s['state']}';
    final active = manager.activeFor(projectId);
    final finished = lineageHead(manager, projectId);
    Map<String, Object?> exec(Execution e) => {
      'id': e.id,
      'state': e.state.name,
      'lifecycle': e.lifecycle,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: e.reportedModel ?? AgentIds.unverifiedModel,
      BridgeKeys.effort: e.effort,
      'objective': e.objective,
      'started_at': (e.startedAt ?? e.createdAt).toIso8601String(),
      'finished_at': e.finishedAt?.toIso8601String(),
      'held_reason': e.heldReason,
      'run_status': runStatusOf(e, manager.config.project(e.projectId)),
      'branch_check': ?e.branchCheck,
      'owner_cancelled': e.cancellation != null,
      'cancellation': e.cancellation,
      'milestone': MilestoneIdentity.of(
        e,
        manager.get,
        noun: manager.config.project(e.projectId)?.milestoneNoun ?? 'Milestone',
        legacyPattern: manager.config
            .project(e.projectId)
            ?.legacyMilestonePattern,
      ).toJson(),
    };
    final rec = finished == null ? null : completions?.read(finished);
    final review = (rec?['review'] as Map?)?['status'] as String?;
    final cont = continuation.evaluate(projectId);
    final held = manager.heldFor(projectId);
    final recoveryAuthorized =
        finished != null &&
        ((autonomy?.recoveries.authorizes(finished) ?? false) ||
            ((s['planned'] as Map?)?['approval'] as Map?)?['state'] ==
                'approved');
    final ownerCancelled =
        finished != null &&
        finished.state == ExecutionState.cancelled &&
        (finished.cancellation != null || finished.cancelRequested) &&
        !recoveryAuthorized;
    String next;
    String? notice;
    if (held.isNotEmpty) {
      next = 'Queued assignment held; automation $state';
      notice =
          'Automation $state. The queued assignment ${held.first.id} is '
          'held and starts only after Resume, or can be cancelled.';
    } else if (active != null &&
        active.lifecycle == 'queued' &&
        state != 'enabled') {
      next = 'Execution queued; automation $state';
      notice =
          'Automation $state. The queued execution ${active.id} awaits process start. No successor will start automatically.';
    } else if (active != null && active.lifecycle == 'queued') {
      next = 'Execution queued';
    } else if (active != null && state != 'enabled') {
      next = 'Execution running; automation $state';
      notice =
          'Automation $state. The current execution continues. No successor '
          'will start automatically.';
    } else if (active != null) {
      next = 'Execution running';
    } else if (ownerCancelled) {
      next = 'Recovery needs explicit authorization';
      notice =
          'Execution cancelled by owner. Recovery requires explicit '
          'authorization.';
    } else if ((completions?.awaitingReview(projectId) ?? const [])
        .isNotEmpty) {
      next = 'Awaiting review';
    } else if ((cont?.toJson()['pending_owner_decisions'] as List?)
            ?.isNotEmpty ==
        true) {
      next = 'Owner decision';
    } else if (state != 'enabled') {
      next = 'Automation $state';
    } else if (cont?.toJson()['actionable'] == true) {
      next = 'Ready successor';
    } else if (cont?.toJson()['authority_permits'] == true &&
        cont?.planned == null) {
      next = 'Authority permits a successor; none proposed';
    } else {
      next = 'Idle';
    }
    return {
      'automation_state': state,
      'current_execution': active == null ? null : exec(active),
      'latest_execution': finished == null ? null : exec(finished),
      'latest_review': review ?? (finished == null ? null : 'pending'),
      'next_action': next,
      'notice': notice,
      'held_executions': [for (final e in held) e.id],
    };
  }
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

/// The stored plan as it stands now. A launched plan keeps its stored
/// `approval` (an autonomous plan's stays "pending" forever: no owner approval
/// was ever asked for), so it is restated here and the stored value kept in
/// `recorded_approval`; `assignment_state` names where the assignment is:
/// `awaiting_owner`, `queued`, `blocked` (with `blocked_because`), `running`,
/// `completed`, `failed`, `cancelled`, `superseded` or `rejected`. Nothing
/// is stored and no approval is inferred.
Map<String, Object?>? plannedAssignmentView(
  Map? planned, {
  Execution? execution,
  Map<String, Object?>? continuation,
  ProjectConfig? project,
}) {
  if (planned == null) return null;
  final view = Map<String, Object?>.from(planned);
  final approval = planned['approval'] as Map?;
  final status = '${planned['status']}';
  if (status != 'planned' && approval?['state'] == 'pending') {
    view['recorded_approval'] = approval;
    view['approval'] = planned['continuation_mode'] == 'autonomous'
        ? {
            'state': 'not_required',
            'note': 'Started under the project\'s autonomous authority; no owner approval was requested.',
          }
        : {
            'state': 'not_recorded',
            'note': 'No owner approval was recorded for this plan before it left the planned state.',
          };
  }
  final cp = continuation?['planned'] as Map?;
  // Older stored plans carry no proposal id: such a plan never matches.
  final blocked = cp != null &&
          planned['proposal_id'] != null &&
          cp['proposal_id'] == planned['proposal_id']
      ? cp['launch_blocked_because'] as String?
      : null;
  view['assignment_state'] = switch (status) {
    // A launched plan whose execution cannot start is `held`, never `launched` or `running` (2026-11-24).
    'launched' || 'started' when execution != null && runStatusOf(execution, project)['state'] == 'held' => 'held',
    'launched' || 'started' => switch (execution?.lifecycle) {
      null => 'launched',
      'finalizing' => 'running',
      final l => l,
    },
    'planned' when approval?['state'] == 'rejected' => 'rejected',
    'planned' when blocked != null && blocked.isNotEmpty => 'blocked',
    'planned' when cp?['needs_user_confirmation'] == true => 'awaiting_owner',
    'planned' => 'queued',
    _ => status,
  };
  if (view['assignment_state'] == 'blocked') view['blocked_because'] = blocked;
  if (execution != null && (status == 'launched' || status == 'started')) {
    final run = runStatusOf(execution, project);
    view['run_status'] = run;
    if (run['state'] == 'held') view['held_reason'] = run['held_reason'];
  }
  return view;
}
