import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config.dart' show Governance;
import '../errors.dart' show ToolError;
import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../log.dart';
import '../security/redact.dart';
import '../state_lock.dart';
import 'automation.dart';
import 'bridge_constants.dart';
import 'continuation.dart';
import 'completion.dart';

/// Launches the next cycle through the same gates as `run_claude_task`
/// (the tool itself); returns the started (or already started) execution's
/// id, or throws with the refusal.
typedef ContinuationLaunch =
    Future<String> Function(String projectId, Map<String, Object?> args);

/// Whether a continuation event reached ChatGPT: the delivery record of the
/// predecessor's continuation event, or null when none was queued.
typedef ContinuationDelivery = Map<String, Object?>? Function(Execution e);

/// Keeps authorized engineering moving without becoming a second
/// orchestrator. ChatGPT reviews, plans and normally launches each cycle;
/// this pass only notices, from durable state, the one case where nothing
/// would ever move again: an authorized, published plan
/// (`propose_next_assignment`) that the reviewer's run left unlaunched.
///
/// It never invents an assignment, never launches without a published
/// plan, never decides a review or an owner decision, and launches only
/// through `run_claude_task` (one successor per predecessor, the same
/// owner-authorization and autonomy gates, an identical request returning
/// the existing successor). A typed proposal is durable scheduling intent
/// once its exact owner approval or explicit project authority permits it.
/// The reviewer's liveness and owner-report ordering are not launch gates.
/// Legacy records without typed identity retain the report/delivery fallback.
/// No eligibility decision relies on elapsed time.
///
/// Every pass records the project's continuation state and why nothing is
/// running in `state/continuation/<project>.json`, so a genuinely idle
/// project (no next assignment) is never confused with a missed launch.
class ContinuationReconciler {
  ContinuationReconciler(
    this.manager, {
    required this.automation,
    required this.recordOf,
    required this.launch,
    this.delivery,
  });

  final ExecutionManager manager;
  final AutomationControl automation;
  final Map<String, Object?>? Function(Execution e) recordOf;
  final ContinuationLaunch launch;
  final ContinuationDelivery? delivery;
  final Map<String, Future<Map<String, Object?>>> _chains = {};
  final StreamController<String> _changes = StreamController.broadcast();
  Timer? _timer;
  StreamSubscription<String>? _sub;
  StreamSubscription<String>? _savedSub;
  final Set<String> _queuedOnChange = {};
  bool _disposed = false;

  ContinuationPolicy get policy => automation.continuation;

  /// Project ids whose recorded continuation state changed.
  Stream<String> get changes => _changes.stream;

  String _path(String projectId) =>
      '${manager.config.stateDir}/continuation/$projectId.json';

  /// The last recorded state of [projectId] (empty before the first pass).
  Map<String, Object?> read(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return const {};
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return const {};
    }
  }

  /// Reconciles every project now and on each lifecycle change, then on a
  /// steady interval (a resource bound, never a deadline: the same pass
  /// repeats while nothing changes).
  void start({Duration interval = const Duration(minutes: 1)}) {
    _sub = manager.lifecycleChanges.listen((id) {
      final e = manager.get(id);
      if (e != null) unawaited(reconcile(e.projectId, trigger: 'lifecycle'));
    });
    // A proposal saved (or changed) after a review is acted on at once: its approval is checked and linked and an
    // authorized successor starts in the same pass, never only on the next scan.
    // Changes arriving while a pass is already queued are covered by it (it reads the state when it starts).
    _savedSub = automation.changes.listen((projectId) {
      if (_queuedOnChange.add(projectId)) {
        unawaited(reconcile(projectId, trigger: 'automation_change'));
      }
    });
    _timer = Timer.periodic(interval, (_) => unawaited(reconcileAll('scan')));
    unawaited(reconcileAll('start'));
  }

  Future<void> reconcileAll(String trigger) async {
    for (final p in manager.config.activeProjects) {
      await reconcile(p.id, trigger: trigger);
    }
  }

  /// One pass for [projectId], serialized per project. Returns the recorded
  /// state.
  Future<Map<String, Object?>> reconcile(
    String projectId, {
    String trigger = 'request',
  }) {
    final prev = _chains[projectId] ?? Future.value(const {});
    final next = prev
        .catchError((Object _) => const <String, Object?>{})
        .then((_) {
          if (trigger == 'automation_change') _queuedOnChange.remove(projectId);
          return _reconcile(projectId, trigger);
        });
    _chains[projectId] = next;
    return next;
  }

  Future<Map<String, Object?>> _reconcile(
    String projectId,
    String trigger,
  ) async {
    if (_disposed) return read(projectId);
    try {
      return await _pass(projectId, trigger);
    } catch (err, st) {
      // A fault of the Bridge itself never leaves an earlier state (or "waiting for the owner") on display: it is
      // recorded as an internal error, and the next pass (a lifecycle change, a saved proposal or the scan) retries.
      final message = redact('$err');
      log('Continuation: reconciliation of $projectId failed (retried on the next pass): $message\n$st');
      _record(projectId, {
        'state': 'blocked',
        'blocked_by': 'internal_error',
        'blocked_actor': blockerActor('internal_error'),
        'next_actor': 'bridge',
        'reason': 'internal error while reconciling: $message; the Bridge retries on its next pass',
        'internal_error': message,
        'automation': automation.stateOf(projectId),
      }, trigger);
      return read(projectId);
    }
  }

  Future<Map<String, Object?>> _pass(String projectId, String trigger) async {
    // A saved proposal that names a decision-scoped owner authorization is bound to it when (and only when) the whole
    // proposal verifies within the decision. Idempotent; a proposal outside it stays blocked with the precise reason.
    automation.autonomy?.decisions?.autoBindDecisionProposals(projectId);
    final batch = automation.batches?.active(projectId);
    if (batch != null && batch.cycles.length >= batch.maxCycles) {
      // Persist the owner's finite scope completion after its final review,
      // without requiring an attempted extra execution to discover the bound.
      automation.batches!.blocker(batch);
    }
    final queued = await _startQueued(projectId, trigger);
    if (queued != null) {
      final after = {...assess(projectId), 'queue_start': queued};
      if (queued['launched'] case final Map l) after['launched'] = l;
      _record(projectId, after, trigger);
      return read(projectId);
    }
    var a = assess(projectId);
    if (a['state'] == 'ready' && a['launch_now'] == true) {
      a = await _launch(projectId, a);
      if (a['launched'] case final Map l) a['launched'] = {...l, 'trigger': trigger};
    }
    _record(projectId, a, trigger);
    return read(projectId);
  }

  /// The owner's next waiting request of a simple-governance project, started with its saved text exactly once nothing
  /// blocks it ([RequestQueue.autoStart]): the Bridge publishes the proposal from the request (no separate approval:
  /// queuing it was the owner's approval) and launches it through `run_agent_task`, so every launch gate still applies.
  /// A plan it published that did not start (for example the subscription check refused) is launched again on the next
  /// pass. Null when there is nothing to start.
  Future<Map<String, Object?>?> _startQueued(String projectId, String trigger) async {
    final queue = automation.requests;
    final project = manager.config.project(projectId);
    if (project == null || project.governance != Governance.simple || manager.activeFor(projectId) != null) return null;
    if (automation.blocker(projectId) != null) return null;
    final state = automation.read(projectId);
    final cont = policy.evaluate(projectId);
    String? proposalId;
    Map<String, Object?>? entry;
    final plan = state['planned'] as Map?;
    final link = plan?['queued_request'] as Map?;
    if (plan != null && plan['status'] == 'planned' && link != null && plan['queue_started_by_bridge'] == true) {
      if (plan['follows_execution_id'] != cont?.predecessor.id || cont?.successor != null) return null;
      proposalId = '${plan['proposal_id']}';
      entry = queue.find(projectId, '${link['queue_id']}');
    } else {
      final next = queue.autoStart(projectId, state);
      if (next == null || !next.eligible) return null;
      entry = next.entry;
      try {
        final published = await automation.proposeFromArguments(project, {
          'queue_id': entry['queue_id'],
          'objective': '${entry['title']}'.length >= 5 ? entry['title'] : 'Owner request: ${entry['title']}',
          'follows_execution_id': ?cont?.predecessor.id,
          'acceptance_criteria':
              'Carried out exactly as the owner\'s saved request states, with the checks it names, and independently reviewed.',
          'starts_automatically': true,
          'protected_operations_excluded': true,
        });
        proposalId = '${published['proposal_id']}';
        automation.markQueueStarted(projectId, proposalId);
      } on ToolError catch (err) {
        log('Queue: ${entry['queue_id']} of $projectId was not proposed: ${err.message}');
        return {'queue_id': entry['queue_id'], 'title': entry['title'], 'outcome': 'not_started', 'reason': err.message};
      }
    }
    try {
      final id = await launch(projectId, {'project': projectId, 'proposal_id': proposalId});
      // Held (for example the checkout is off its branch rule) is reported as held, never as started (2026-11-24).
      final run = switch (manager.get(id)) { null => null, final x => runStatusOf(x, project) };
      final held = run?['state'] == 'held';
      log('Queue: ${held ? 'accepted but HELD' : 'started'} the owner\'s request ${entry['queue_id']} of $projectId as $id ($trigger)'
          '${held ? ': ${run!['held_reason']}' : ''}.');
      return {
        'queue_id': entry['queue_id'],
        'title': entry['title'],
        'outcome': held ? 'held' : 'started',
        'run_status': ?run,
        if (held) 'held_reason': run!['held_reason'],
        'launched': {
          'execution_id': id,
          'state': ?run?['state'],
          'at': DateTime.now().toUtc().toIso8601String(),
          'after': cont?.predecessor.id,
          'because': 'the owner queued this request; queuing it is the approval to run it',
          'queue_id': entry['queue_id'],
        },
      };
    } catch (err) {
      final message = redact('$err');
      log('Queue: request ${entry['queue_id']} of $projectId was proposed but did not start: $message');
      return {'queue_id': entry['queue_id'], 'title': entry['title'], 'outcome': 'not_started', 'reason': message, 'proposal_id': proposalId};
    }
  }

  /// Where [projectId]'s continuation stands and why, from the shared
  /// continuation decision (no writes). `state` is one of:
  /// - `running`: Claude Code is working (the successor, or other work);
  /// - `no_executions`: nothing has run yet;
  /// - `paused` / `stopped`: the owner's control;
  /// - `awaiting_review`: the latest execution has no recorded review;
  /// - `waiting_for_owner`: an owner decision, recovery or protected
  ///   operation blocks the next step;
  /// - `blocked`: another gate refuses it (named in `reason`);
  /// - `ready`: a published plan may launch now (`launch_now` once the
  ///   reviewer's run demonstrably left it);
  /// - `awaiting_next_action`: reviewed, but no explicit next action exists;
  /// - `goal_completed`: the reviewer explicitly completed the defined effort;
  /// - `manual`: no batch or persistent autonomy, the user starts each
  ///   assignment.
  Map<String, Object?> assess(String projectId) {
    final active = manager.activeFor(projectId);
    final cont = policy.evaluate(projectId);
    final control = automation.stateOf(projectId);
    Map<String, Object?> out(
      String state,
      String reason, {
      Map<String, Object?> extra = const {},
    }) => {
      'state': state,
      'reason': reason,
      'automation': control,
      'active_execution': active?.id,
      'predecessor': cont?.predecessor.id,
      'successor': cont?.successor?.id,
      'continuation_state': cont?.state,
      'blocked_actor': cont?.blockedActor,
      'authority': cont?.authority,
      'effort_id': (automation.autonomy?.read(projectId)['development_effort'] as Map?)?['id'],
      ...extra,
      'next_actor': nextActor(state, launchNow: extra['launch_now'] == true, blockedBy: extra['blocked_by'] as String?),
    };
    if (active != null) {
      final agentName = agentDisplayName(active.agent);
      final isQueued = active.lifecycle == 'queued';
      final isFinalizing = active.lifecycle == 'finalizing';
      return out(
        isQueued ? 'queued' : (isFinalizing ? 'finalizing' : 'running'),
        isQueued
            ? '$agentName task ${active.id} is queued (process start not yet recorded)'
                  '${active.objective == null ? '' : ': ${active.objective}'}'
            : isFinalizing
            ? 'the Bridge is finalizing evidence for ${active.id}'
            : '$agentName is working on ${active.id}'
                  '${active.objective == null ? '' : ': ${active.objective}'}',
        extra: {'active_lifecycle': active.lifecycle},
      );
    }
    if (cont == null) return out('no_executions', 'nothing has run yet');
    if (control != 'enabled') {
      return out(
        control,
        'the owner ${control == 'paused' ? 'paused' : 'stopped'} automation'
        '${cont.blockedBecause == null ? '' : ' (${cont.blockedBecause})'}',
      );
    }
    if (cont.block?.code == 'goal_completed') return out('goal_completed', cont.block!.reason);
    if (cont.block?.code == 'batch' && automation.batches?.read(projectId)?.status == 'complete') return out('stopped', cont.block!.reason);
    if (cont.block?.code == 'review_disposition') return out('awaiting_review_disposition', cont.block!.reason);
    final block = cont.block;
    if (block != null) {
      if (block.code == 'review') {
        return out('awaiting_review', block.reason);
      }
      return out(
        const {
              'owner_recovery',
              'owner_judgment',
              'protected_operation',
            }.contains(block.code)
            ? 'waiting_for_owner'
            : block.code == 'approval_check'
            ? 'checking_approval'
            : 'blocked',
        block.reason,
        extra: {'blocked_by': block.code},
      );
    }
    if (cont.plannedBlock != null) {
      return out(
        const ['assignment_approval','owner_judgment','protected_operation','owner_recovery'].contains(cont.plannedBlock!.code)
            ? 'waiting_for_owner'
            : cont.plannedBlock!.code == 'approval_check'
            ? 'checking_approval'
            : 'blocked',
        cont.plannedBlock!.reason,
        extra: {
          'blocked_by': cont.plannedBlock!.code,
          'proposal_id': cont.planned?['proposal_id'],
        },
      );
    }
    if (cont.planned == null) {
      final post = automation.postReviewStatus(projectId);
      return out('${post['state']}', '${post['reason'] ?? post['authority_note'] ?? 'Review completed; waiting for the explicit next action.'}', extra: {'post_review':post});
    }
    if (cont.authority == 'manual' && !cont.authorized) {
      return out(
        'manual',
        cont.planned == null
            ? 'no approved batch or persistent autonomy: the user starts '
                  'each assignment, and none is proposed'
            : 'a next assignment is proposed; the user confirms it in '
                  'ChatGPT (no batch or persistent autonomy)',
      );
    }
    final record = recordOf(cont.predecessor) ?? const {};
    final report = record['owner_report'] as Map?;
    final planned = cont.planned!;
    if (planned['assignment'] is! String) {
      return out(
        'blocked',
        'the planned assignment\'s text was not recorded; the reviewer '
            'launches it with run_claude_task',
      );
    }
    // State, never elapsed time: the reviewer's run reported (it ended),
    // or the event that should wake it could not be delivered.
    final reported = report != null;
    // A plan judged on facts that changed since (a reclassification of the
    // predecessor's evidence) or one that must state how it stays clear of
    // a denied protected step is the reviewer's to launch, never the
    // Bridge's.
    final reclassified = ((record['reclassifications'] as List?) ?? const [])
        .whereType<Map>()
        .where(
          (x) => !reviewEvidenceMatches(
            cont.predecessor,
            record,
            planned['review_evidence_identity'],
          ),
        )
        .map((x) => '${x['at']}')
        .where((at) => at.compareTo('${planned['at']}') > 0)
        .firstOrNull;
    final protectedStep = ((record['denials_needing_user'] as int?) ?? 0) > 0;
    if (reclassified != null ||
        (protectedStep && planned['proposal_id'] == null)) {
      return out(
        'ready',
        reclassified != null
            ? 'the planned assignment predates the reclassification of '
                  '${cont.predecessor.id}\'s evidence ($reclassified); the '
                  'reviewer re-plans or launches it'
            : '${cont.predecessor.id} reached a protected step that needs the '
                  'user; the reviewer launches the plan stating that it '
                  'excludes it',
        extra: {
          'launch_now': false,
          'planned_sha256': planned['sha256'],
          'proposal_id': planned['proposal_id'],
          'planned_objective': planned['objective'],
          'kind': cont.kind,
        },
      );
    }
    final undeliverable = _undeliverable(cont.predecessor);
    // Publishing a complete typed proposal is a durable scheduling intent.
    // Its exact owner approval or explicit project autonomy is sufficient;
    // the reviewer's run and owner-report ordering are not launch gates.
    final published = planned['proposal_id'] != null && cont.authorized;
    final why = published
        ? 'its exact proposal is durably authorized'
        : reported
        ? 'the reviewer\'s run reported (${report['recorded_at']}) without '
              'launching the planned assignment'
        : undeliverable;
    return out(
      'ready',
      why == null
          ? 'the planned assignment is authorized; the reviewer\'s run '
                'launches it'
          : 'the planned assignment is authorized and $why: the Bridge '
                'launches it',
      extra: {
        'launch_now': why != null,
        'planned_sha256': planned['sha256'],
        'planned_objective': planned['objective'],
        'kind': cont.kind,
      },
    );
  }

  /// Who acts next in [state]: `claude` (working), `bridge` (it acts by itself), `chatgpt` (the reviewer must review,
  /// propose or launch), `owner` (an owner decision is open) or null (nothing is expected).
  static String? nextActor(String state, {bool launchNow = false, String? blockedBy}) => switch (state) {
    'running' => 'claude',
    'blocked' when const {'stale_proposal', 'effort_scope', 'approval_check_failed', 'authority_link_obsolete', 'evidence_conflict'}.contains(blockedBy) => 'chatgpt',
    'blocked' when blockedBy == 'effort_workspace' => 'owner',
    'queued' || 'finalizing' || 'checking_approval' || 'blocked' => 'bridge',
    'ready' => launchNow ? 'bridge' : 'chatgpt',
    'awaiting_review' || 'awaiting_review_disposition' || 'awaiting_next_action' => 'chatgpt',
    'waiting_for_owner' || 'manual' || 'paused' || 'stopped' => 'owner',
    _ => null,
  };

  /// Why the predecessor's continuation event cannot wake the reviewer,
  /// or null while it was delivered, is pending, or none was needed.
  String? _undeliverable(Execution e) {
    final d = delivery?.call(e);
    if (d == null) return null;
    final states = [
      for (final v in ((d['deliveries'] as Map?) ?? const {}).values)
        '${(v as Map)['state']}',
    ];
    if (states.isEmpty) return 'no ChatGPT subscription received its event';
    if (states.any((s) => s == 'delivered' || s == 'pending')) return null;
    return 'its continuation event could not be delivered '
        '(${states.toSet().join(', ')})';
  }

  Future<Map<String, Object?>> _launch(
    String projectId,
    Map<String, Object?> a,
  ) async {
    final cont = policy.evaluate(projectId);
    final planned = cont?.planned;
    if (cont == null ||
        planned == null ||
        !cont.authorized ||
        cont.plannedBlock != null ||
        planned['sha256'] != a['planned_sha256']) {
      return assess(projectId); // Changed meanwhile: judge it again.
    }
    final kind = cont.kind ?? 'next';
    final reason = cont.evidenceConflict ?? '${cont.review['note'] ?? ''}';
    try {
      final id = await launch(
        projectId,
        planned['proposal_id'] != null
            ? {'project': projectId, 'proposal_id': planned['proposal_id']}
            : {
                'project': projectId,
                'assignment': planned['assignment'],
                'objective': planned['objective'],
                'acceptance_criteria': planned['acceptance_criteria'],
                // The plan was published (dashboard, get_automation_status) before
                // it was eligible: the visibility the launch rules require.
                'shown_to_user': true,
                'follows_execution_id': cont.predecessor.id,
                'continuation_kind': kind,
                if (kind == 'correction')
                  'correction_reason':
                      'Planned correction of ${cont.predecessor.id}: '
                      '${reason.length > 600 ? '${reason.substring(0, 600)}…' : reason}',
                // Only launched when no denial needs the user ([assess]); as the
                // continuation decision evaluated it.
                'protected_operations_excluded': true,
              },
      );
      final run = switch (manager.get(id)) { null => null, final x => runStatusOf(x, manager.config.project(projectId)) };
      log(
        'Continuation: ${run?['state'] == 'held' ? 'accepted but HELD' : 'launched'} planned $kind cycle $id after ${cont.predecessor.id}.',
      );
      return {
        ...assess(projectId),
        'run_status': ?run,
        'launched': {
          'execution_id': id,
          'state': ?run?['state'],
          'at': DateTime.now().toUtc().toIso8601String(),
          'after': cont.predecessor.id,
          'because': a['reason'],
        },
      };
    } catch (err) {
      final message = redact('$err');
      log(
        'Continuation: planned cycle after ${cont.predecessor.id} not launched: $message',
      );
      return {
        ...a,
        'state': 'blocked',
        'blocked_by': 'launch_refused',
        'blocked_actor': blockerActor('launch_refused'),
        'next_actor': 'bridge',
        'reason': 'the planned assignment was refused at launch: $message',
        'launch_error': message,
      };
    }
  }

  void _record(String projectId, Map<String, Object?> a, String trigger) {
    if (_disposed) return;
    final f = File(_path(projectId))..parent.createSync(recursive: true);
    var changed = false;
    StateLock.run('${f.path}.lock', () {
      final before = read(projectId);
      final now = DateTime.now().toUtc().toIso8601String();
      final same =
          before['authority'] == a['authority'] &&
          before['effort_id'] == a['effort_id'] &&
          before['state'] == a['state'] &&
          before['reason'] == a['reason'] &&
          before['predecessor'] == a['predecessor'];
      changed = !same;
      final r = {
        ...a,
        'since': same ? before['since'] : now,
        'checked_at': now,
        'trigger': trigger,
        // The Bridge's own launches, kept as audit.
        'launches': [
          ...((before['launches'] as List?) ?? const []),
          if (a['launched'] case final Map l) l,
        ],
      };
      final tmp = File('${f.path}.tmp')
        ..writeAsStringSync(const JsonEncoder.withIndent(' ').convert(r));
      tmp.renameSync(f.path);
    });
    if (changed && !_changes.isClosed) _changes.add(projectId);
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _sub?.cancel();
    _savedSub?.cancel();
    _changes.close();
  }
}
