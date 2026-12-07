import 'lineage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../log.dart';
import '../mcp/mcp_event_outbox.dart';
import '../mcp/mcp_events.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'automation.dart';
import 'event_timeline.dart' show pacificDisplay;
import 'owner_decisions.dart';

/// The meaningful stopping points of a project, derived only from committed, persisted state, and the durable,
/// de-duplicated publication of each as an MCP event.
///
/// A stopping point is a moment the owner needs to know about: a decision or approval is required, a prerequisite
/// is missing, a failure leaves the work unable to continue, automation was paused or stopped, or a bounded task
/// ended with no justified next step. Completed work awaiting review is `execution.completed` and is not repeated
/// here. Ordinary progress, status changes, tool calls and routine authorized corrections are not stopping points
/// and publish nothing: a point exists only while a derived condition holds.
///
/// Identity. Each point has a `key` naming the condition (a decision id, a blocker signature, the automation state
/// and when it was set ...). A condition that holds across scans is one occurrence and is published once; when it
/// stops holding (resolved) and later holds again, it is a new occurrence with its own event id, so a returning
/// blocker is distinguishable from its earlier occurrence, and an unchanged pending decision never produces a
/// second request. The ledger (`state/stopping_points/<project>.json`) is written before publication and every scan
/// re-offers the active points to the outbox, whose records are idempotent per event id, so a crash between the two
/// loses nothing and a restart duplicates nothing.
class StoppingPoints {
  StoppingPoints({
    required this.automation,
    required this.outbox,
    this.center,
    this.debounce = const Duration(milliseconds: 250),
    this.desktop,
    this.channel,
  });

  /// Sends a "request held" event to the project's supervisor channel (2026-11-25) at the first sight of each occurrence
  /// of a held queued request, once, so a Claude supervisor reports it at once. Null: not sent (the desktop notification
  /// and the MCP event still are). The receiver decides whether the project is supervised by Claude.
  final Future<Object?> Function(Map<String, Object?> event)? channel;

  /// Sends the owner a desktop notification (macOS) when a run becomes held, finishes on the wrong branch, or the next
  /// queued request waits for a fix of the last task: the first
  /// sight of each occurrence, once (2026-11-24). Null: no desktop notification (the MCP event is still published).
  final Future<Object?> Function(String title, String message)? desktop;
  static const desktopKinds = {'execution_held', 'finished_on_wrong_branch', 'queue_waiting_for_fix'};

  final AutomationControl automation;
  final McpEventOutbox outbox;
  final OwnerDecisionCenter? center;

  /// Coalesces the burst of change signals one transition produces into a single scan (a latency choice, not a
  /// limit: nothing is dropped, the scan reads current persisted state).
  final Duration debounce;

  final _timers = <String, Timer>{};
  final _chains = <String, Future<void>>{};
  final _subs = <StreamSubscription<Object?>>[];
  bool _disposed = false;

  String get _stateDir => automation.manager.config.stateDir;
  String _ledgerPath(String projectId) => '$_stateDir/stopping_points/$projectId.json';

  // ------------------------------------------------------------------ derive

  /// The stopping points that hold right now for [projectId], from persisted state. Pure: publishes nothing.
  List<Map<String, Object?>> derive(String projectId) {
    final project = automation.manager.config.project(projectId);
    if (project == null) return const [];
    final manager = automation.manager;
    final active = manager.activeFor(projectId);
    final activeRun = active == null ? null : runStatusOf(active, project);
    final held = activeRun?['state'] == 'held';
    final running = {
      'running': active != null && active.lifecycle != 'queued',
      'queued': active != null && active.lifecycle == 'queued' && !held,
      if (held) 'held': true,
      'execution_id': active?.id,
      'state': held ? 'held' : active?.lifecycle,
      'note': active == null
          ? 'No Claude Code process is running for this project.'
          : held
          ? '${active.id} is held and has not started: ${activeRun!['held_reason']}'
          : '${active.id} is ${active.lifecycle}; it is not the stopped work described here.',
    };
    final points = <Map<String, Object?>>[];

    Map<String, Object?> point(
      String name,
      String kind,
      String key, {
      required String label,
      required String what,
      required String why,
      required String handling,
      required String who,
      required String action,
      Map<String, Object?> control = const {},
      String? executionId,
      Map<String, Object?>? decision,
      List<Object?>? blockers,
      Map<String, Object?>? extra,
    }) => {
      'name': name,
      'kind': kind,
      'key': key,
      'project_id': projectId,
      'execution_id': executionId,
      'label': label,
      'what': what,
      'why': why,
      'handling': handling,
      'next_action': {'who': who, 'action': action, if (control.isNotEmpty) 'control': control},
      'running': running,
      'decision': ?decision,
      'blockers': ?blockers,
      ...?extra,
    };

    // 1. Automation paused or stopped.
    final control = automation.read(projectId);
    if (control['state'] == 'paused' || control['state'] == 'stopped') {
      final state = '${control['state']}';
      points.add(point(
        automationStopped,
        'automation_$state',
        'automation:$state:${control['at'] ?? ''}',
        label: state == 'paused' ? 'Automation paused' : 'Automation stopped',
        what: 'Automation for ${project.name} was $state${control['by'] == null ? '' : ' by ${control['by']}'}.',
        why: '${control['reason'] ?? 'The owner asked for it.'}',
        handling: active == null
            ? 'Nothing is running and nothing new will start. Reviews of finished work still happen.'
            : active.lifecycle == 'queued'
            ? 'The queued task ${active.id} is held until Resume or cancellation; nothing new starts.'
            : 'The running task ${active.id} finishes normally and is then reviewed; nothing new starts.',
        who: 'owner',
        action: 'Resume automation when you want work to continue. Resuming never starts anything by itself, and ChatGPT resumes only when you ask in your own words.',
        control: {'monitor': 'Automation > Resume', 'chat_tool': 'resume_automation (only on the owner\'s explicit request)'},
      ));
    }

    // 1b. A run that was accepted but cannot start, for any reason other than pause/stop (point 1 covers those), and
    // 1c. a run that finished on a branch the project does not allow while the checkout is still there (2026-11-24).
    if (held && !const {'paused', 'stopped'}.contains(control['state'])) {
      final run = activeRun!;
      final command = run['action_command'] as String?;
      points.add(point(
        workBlocked,
        'execution_held',
        'held:${active!.id}:${sha8(run['held_reason'])}',
        label: 'Waiting for you: a run is held and has not started',
        what: '${active.id} (${active.objective ?? 'the next run'}) was accepted but has not started. Nothing is running.',
        why: '${run['held_reason']}',
        handling: run['starts_by_itself'] == true
            ? 'It is kept exactly as accepted. Once the cause is fixed the Bridge notices within about '
                  '${manager.holdRecheck.inSeconds} seconds and starts it by itself; no Resume and no new approval is needed.'
            : 'It is kept exactly as accepted and starts only after the action below.',
        who: '${run['next_actor']}',
        action: '${run['next_action']}${command == null ? '' : ' Command: $command'}',
        control: {'monitor': 'Overview > Waiting for you', 'command': ?command},
        executionId: active.id,
        extra: {'run_status': run},
      ));
    } else if (active == null && project.hasBranchPolicy) {
      final last = manager.recent(projectId, limit: 1).firstOrNull;
      final check = last?.branchCheck;
      if (last != null && check?['state'] == 'finished_on_wrong_branch') {
        final current = Process.runSync('git', ['rev-parse', '--abbrev-ref', 'HEAD'], workingDirectory: project.path);
        final now = current.exitCode == 0 ? '${current.stdout}'.trim() : null;
        if (project.branchViolation(now) != null) {
          final command = check!['action_command'] as String?;
          final commit = '${check['run_commit'] ?? ''}';
          final short = commit.length > 12 ? commit.substring(0, 12) : commit;
          points.add(point(
            workBlocked,
            'finished_on_wrong_branch',
            'wrong_branch:${last.id}:${check['run_commit'] ?? ''}',
            label: 'Waiting for you: the last run finished on the wrong branch',
            what: '${last.id} finished on branch ${check['run_branch'] ?? now} (commit $short); ${project.name} allows only '
                '${[?project.branch, ...project.allowedBranches].join(', ')}.',
            why: '${check['reason']}',
            handling: 'Nothing was reset, stashed or discarded, and the run\'s commits stay on its branch. The next run '
                'is held until the checkout is back on ${check['allowed_branch'] ?? 'an allowed branch'}; it then starts by itself.',
            who: 'owner',
            action: '${check['action']}',
            control: {'monitor': 'Overview > Waiting for you', 'command': ?command},
            executionId: last.id,
            extra: {'branch_check': check},
          ));
        }
      }
    }

    // 1d. The owner's next queued request waits for a fix of the last task (2026-11-24: held means visible). The Monitor shows
    // "Waiting for a fix" with the reason, the failing check and the one action, never only "awaiting next assignment".
    if (active == null && !const {'paused', 'stopped'}.contains(control['state'])) {
      final first = ((automation.requests.view(projectId)['waiting'] as List?) ?? const []).whereType<Map>().firstOrNull;
      final fix = first?['status'] == 'waiting_for_fix' ? first!['fix'] as Map? : null;
      if (fix != null) {
        final checks = [for (final c in (fix['checks'] as List? ?? const []).whereType<Map>()) '${c['event_id']}${c['step'] == null ? '' : '/${c['step']}'}'];
        points.add(point(
          workBlocked,
          'queue_waiting_for_fix',
          'fix:${fix['execution_id']}:${fix['cause']}:${sha8(checks.join(','))}',
          label: 'Waiting for a fix',
          what: '${fix['owner_line'] ?? 'Your queued request "${first!['title']}" has not started: it waits for a fix of ${fix['execution_id']}.'}',
          why: '${fix['reason']}',
          handling: 'The request is kept exactly as saved and starts by itself once the fix is accepted or the check is cleared.',
          who: '${fix['who']}',
          action: '${fix['action']}',
          control: {'monitor': 'Overview > What happens next', 'button': ?fix['button']},
          executionId: '${fix['execution_id']}',
          extra: {'fix': fix, 'queue_id': first!['queue_id'], 'title': first['title']},
        ));
      }
    }

    // 2. Owner decisions that wait for the owner.
    for (final d in (center?.overview(project: projectId)['needs_decision'] as List? ?? const []).whereType<Map>()) {
      final waiting = d['state'] == 'pending' || d['selection_pending'] == true;
      if (!waiting) continue;
      final summary = (d['summary'] as Map?) ?? const {};
      final options = [
        for (final o in (summary['options'] as List? ?? const []).whereType<Map>())
          {
            'id': o['id'],
            'title': o['title'],
            'description': o['description'],
            'button_label': o['button_label'],
            'consequence': o['consequence'],
            'authorizes': o['authorizes'],
          },
      ];
      final recommendation = summary['recommendation'];
      final executionId = d['execution_id'] as String?;
      points.add(point(
        ownerDecisionRequired,
        d['selection_pending'] == true ? 'decision_selection' : 'decision',
        'decision:${d['id']}',
        label: d['selection_pending'] == true ? 'Waiting for your option selection' : 'Waiting for your decision',
        what: '${d['title'] ?? summary['title'] ?? 'An owner decision'} needs an answer.',
        why: '${summary['explanation'] ?? d['operation'] ?? ''}',
        handling: [
          'Only the work that depends on this decision waits${('${summary['blocked'] ?? ''}').isEmpty ? '' : ' (${summary['blocked']})'}.',
          '${summary['may_continue'] ?? 'Independent work continues.'}',
          'ChatGPT presents it and never decides, approves or substitutes the recommendation.',
        ].where((x) => x.trim().isNotEmpty).join(' '),
        who: 'owner',
        action: options.isEmpty
            ? 'Open the decision in the Approval Center and choose.'
            : 'Choose one option: ${options.map((o) => '"${o['title']}"').join(' or ')}.',
        control: {
          'monitor': 'Approval Center > ${d['title'] ?? d['id']}',
          'chat_tool': 'submit_owner_decision',
          'decision_id': d['id'],
          'expected_version': d['version'],
          'responses': [
            for (final a in (d['actions'] as List? ?? const []).whereType<Map>())
              {'label': a['label'], 'outcome': a['outcome'], 'option': a['option']},
          ],
          'note': 'In chat the owner answers in their own words and ChatGPT records it with submit_owner_decision; the Approval Center button is the other supported control.',
        },
        executionId: executionId,
        decision: {
          'id': d['id'],
          'kind': d['kind'],
          'question': '${summary['title'] ?? d['title'] ?? ''}',
          'operation': d['operation'],
          'options': options,
          'recommendation': recommendation,
          'evidence': summary['evidence'],
          'blocked': summary['blocked'],
          'may_continue': summary['may_continue'],
          'state': d['state'],
          'version': d['version'],
        },
      ));
    }

    // 3. An assignment proposal waiting for approval.
    final cont = automation.continuation.evaluate(projectId);
    final planned = cont?.planned;
    final blockCode = cont?.plannedBlock?.code;
    if (cont != null &&
        planned != null &&
        planned['proposal_id'] != null &&
        cont.successor == null &&
        const {'assignment_approval', 'evaluation_authorization'}.contains(blockCode)) {
      points.add(point(
        ownerDecisionRequired,
        'proposal_approval',
        'proposal:${planned['proposal_id']}',
        label: 'Waiting for your approval',
        what: 'The next assignment "${planned['objective'] ?? planned['proposal_id']}" is proposed and needs approval before it can start.',
        why: cont.plannedBlock!.reason,
        handling: 'It is saved exactly as proposed and has not started. ChatGPT may explain it but cannot approve it.',
        who: 'owner',
        action: 'Approve or reject this exact assignment.',
        control: {'monitor': 'Approval Center > proposed assignment', 'proposal_id': planned['proposal_id']},
        executionId: cont.predecessor.id,
        decision: {
          'id': planned['proposal_id'],
          'kind': 'assignment_approval',
          'question': 'Approve this exact assignment: ${planned['objective'] ?? ''}',
          'options': [
            {'id': 'approve', 'title': 'Approve', 'consequence': 'It starts once, under exactly this text and scope.'},
            {'id': 'reject', 'title': 'Reject', 'consequence': 'It does not start; ChatGPT proposes a different assignment.'},
          ],
          'recommendation': null,
        },
      ));
    }

    // 4. Blocked, ended.
    final post = automation.postReviewStatus(projectId);
    final latestId = (post['execution_id'] ?? cont?.predecessor.id) as String?;
    if (cont?.block?.code == 'state_unreadable') {
      points.add(point(
        workBlocked,
        'blocked_damaged_state',
        'blocked:damaged:${sha8(cont!.block!.reason)}',
        label: 'Blocked: a durable record is damaged',
        what: 'Work on ${project.name} cannot continue.',
        why: cont.block!.reason,
        handling: 'Nothing was rewritten: the damaged file is preserved. Nothing launches until it is restored.',
        who: 'owner',
        action: 'Restore the damaged state file (a preserved copy sits beside it) or tell ChatGPT/Claude to repair it from the preserved copy.',
        executionId: cont.predecessor.id,
      ));
    } else if (cont != null &&
        cont.successor == null &&
        manager.activeFor(projectId) == null &&
        !points.any((p) => p['name'] == ownerDecisionRequired) &&
        const {'evidence_not_finalized'}.contains(cont.block?.code)) {
      // A stalled Bridge-side prerequisite (retained evidence not finalized). The reviewer's ordinary next steps (a
      // disposition, a conflict correction) are not owner stopping points; they surface through the handoff. Its occurrence is the predecessor, the code and the reason,
      // so a returning block is a new event and an unchanged one is published once. The next actor is stated exactly
      // (the reviewer or the Bridge, never the owner unless the gate says so).
      final b = cont.block!;
      points.add(point(
        workBlocked,
        'blocked_${b.code}',
        'blocked:${cont.predecessor.id}:${b.code}:${sha8(b.reason)}',
        label: 'Blocked: ${b.code}'.replaceAll('_', ' '),
        what: 'Work on ${project.name} cannot continue after ${cont.predecessor.id}.',
        why: b.reason,
        handling: 'No successor was started and none will start until this is resolved. This is not an owner decision unless the next actor says so.',
        who: b.actor ?? 'the Bridge',
        action: b.nextAction ?? b.reason,
        executionId: cont.predecessor.id,
        extra: {'blocked_by': b.code, 'next_actor': b.actor},
      ));
    } else if (post['state'] == 'blocked') {
      final blockers = [
        for (final b in (post['blockers'] as List? ?? const []).whereType<Map>())
          {'kind': b['kind'], 'state': b['state'], 'summary': b['summary']},
      ];
      final signature = sha8(jsonEncode([for (final b in blockers) [b['kind'], b['state']]]));
      points.add(point(
        workBlocked,
        'blocked_${post['blocked_by'] ?? 'prerequisite'}',
        'blocked:$latestId:${post['blocked_by']}:$signature',
        label: 'Blocked: ${post['blocked_by'] ?? 'a prerequisite'}'.replaceAll('_', ' '),
        what: 'Work on ${project.name} stopped at $latestId: ${post['reason'] ?? 'a prerequisite is missing'}',
        why: blockers.isEmpty ? '${post['reason'] ?? ''}' : blockers.map((b) => '${b['kind']}: ${b['summary']}').join(' '),
        handling: 'ChatGPT reports exactly what is missing; nothing is launched until it is resolved.',
        who: 'owner or ChatGPT, as the blocker states',
        action: '${post['reason'] ?? 'Resolve the blocker.'}',
        control: {'monitor': 'Overview > What happens next'},
        executionId: latestId,
        blockers: blockers,
      ));
    } else if (const {'goal_completed', 'experiment_closed', 'stopped'}.contains(post['state'])) {
      final state = '${post['state']}';
      points.add(point(
        workEnded,
        'ended_$state',
        'ended:$latestId:$state:${post['review_at'] ?? post['at'] ?? ''}',
        label: switch (state) {
          'goal_completed' => 'Goal completed',
          'experiment_closed' => 'Experiment closed',
          _ => 'Work ended',
        },
        what: switch (state) {
          'goal_completed' => 'The development goal for ${project.name} was recorded as completed.',
          'experiment_closed' => 'The bounded experiment ended: the candidate is closed and the baseline is preserved.',
          _ => 'The approved work ended.',
        },
        why: '${post['reason'] ?? post['summary'] ?? 'No further step is justified without the owner.'}',
        handling: 'Nothing is queued or running. Acceptance and application improvement are not implied by this ending; they are recorded separately.',
        who: 'owner',
        action: 'Decide whether to start new work: a new hypothesis, budget or adoption needs its own concrete proposal and authority.',
        executionId: latestId,
      ));
    }

    // 5. Failure that leaves the work unable to continue.
    final latest = manager.recent(projectId, limit: 50).where((e) => !isActive(e.state)).firstOrNull;
    if (latest != null && (latest.lifecycle == 'failed' || latest.lifecycle == 'interrupted' || latest.timedOut)) {
      final record = automation.completions?.read(latest);
      final recovery = record?['recovery'] as Map?;
      final needsUser = (recovery?['needs_user'] as List? ?? const []);
      final successor = manager.recent(projectId, limit: 50).any((e) => e.followsExecutionId == latest.id && occupiesSuccessorSlot(e));
      final cannotContinue = !successor && recovery != null && (recovery['recoverable'] == false || needsUser.isNotEmpty);
      if (cannotContinue) {
        final how = latest.timedOut ? 'timed out' : latest.lifecycle == 'interrupted' ? 'was interrupted' : 'failed';
        points.add(point(
          workFailed,
          'failed_${latest.timedOut ? 'timeout' : latest.lifecycle}',
          'failed:${latest.id}',
          label: latest.timedOut ? 'Execution timed out — cannot continue automatically' : 'Execution ${latest.lifecycle} — cannot continue automatically',
          what: 'Execution ${latest.id} $how.',
          why: '${latest.error ?? recovery['classification'] ?? 'The failure is not recoverable by routine correction.'}${needsUser.isEmpty ? '' : ' Needs: ${needsUser.join(', ')}.'}',
          handling: 'The partial work and evidence are preserved. A failure that a routine authorized correction can fix is corrected automatically and produces no event; this one cannot be.',
          who: needsUser.isEmpty ? 'ChatGPT (review) then owner if the review cannot propose a correction' : 'owner',
          action: needsUser.isEmpty
              ? 'Review the execution and record the engineering cause; the owner is asked only if no correction is possible.'
              : 'Provide: ${needsUser.join(', ')}.',
          control: {'monitor': 'Overview > Latest result', 'chat_tool': 'get_error_report'},
          executionId: latest.id,
        ));
      }
    }
    return points;
  }

  /// What the Monitor shows for the current stopping points: the same label and key as the event payload, and the
  /// event id once that occurrence has been committed to the ledger.
  List<Map<String, Object?>> summaries(String projectId) {
    final ledger = readStateJson(_ledgerPath(projectId));
    final active = ((ledger.map?['active'] as Map?) ?? const {}).cast<String, Object?>();
    return [
      for (final p in derive(projectId))
        {
          'name': p['name'],
          'kind': p['kind'],
          'label': p['label'],
          'key': p['key'],
          'execution_id': p['execution_id'],
          'event_id': (active['${p['key']}'] as Map?)?['id'],
          'occurrence': (active['${p['key']}'] as Map?)?['occurrence'],
          'running': (p['running'] as Map)['running'],
          'next_action': p['next_action'],
        },
    ];
  }

  static String sha8(Object? v) => sha256.convert(utf8.encode('$v')).toString().substring(0, 8);

  // ------------------------------------------------------------------ ledger

  Map<String, Object?> _readLedger(String projectId) {
    final r = readStateJson(_ledgerPath(projectId), supportedVersion: 1);
    if (r.missing) return {'schema_version': 1, 'occurrences': <String, Object?>{}, 'active': <String, Object?>{}};
    if (r.fault != null) throw r.fault!;
    return r.map!;
  }

  /// The event body for an occurrence: committed once, immutable, with a state version that changes only when the
  /// facts it states change.
  Map<String, Object?> _body(Map<String, Object?> p, String id, int occurrence, String committedAt) {
    final facts = {...p}..remove('running');
    final data = {
      'event_id': id,
      'project_id': p['project_id'],
      'kind': p['kind'],
      'occurrence': occurrence,
      'state_version': sha8(canonicalJson(facts)) + sha8(id),
      'committed_at': committedAt,
      // The line the reviewer opens its message with, so the owner can tell the messages in the chat apart (2026-11-25).
      if (DateTime.tryParse(committedAt) != null)
        'time_line': '[${pacificDisplay(DateTime.parse(committedAt).toUtc())} · ${p['project_id']} · ${p['label']}]',
      'execution_id': p['execution_id'],
      'label': p['label'],
      'what': p['what'],
      'why': p['why'],
      'handling': p['handling'],
      'next_action': p['next_action'],
      'running': p['running'],
      if (p['decision'] != null) 'decision': p['decision'],
      if (p['blockers'] != null) 'blockers': p['blockers'],
      'instructions': _instructions(p),
    };
    return {'eventId': id, 'name': p['name'], 'timestamp': committedAt, 'data': data, 'cursor': null};
  }

  static String _instructions(Map<String, Object?> p) {
    final common =
        'Begin your message with this payload\'s time_line, exactly as given. Tell the owner in this chat, in plain words, using only this payload: what finished or stopped, why, what is being done about it, the exact next action and who must do it, and whether anything is still running. A repeat of this event_id is already handled: do not ask again, do not start work. The Bridge cannot confirm the message is displayed or pushed.';
    return switch (p['name']) {
      ownerDecisionRequired =>
        'Present the question, each option with its consequence, and the recommendation. Do not choose, approve or substitute the recommendation for the owner; record only the owner\'s own words with submit_owner_decision (decision_id and expected_version from next_action.control), or point to the Approval Center. Independent work is not blocked by this. $common',
      workBlocked => 'This is a blocker, not a question: do not invent an approval request. If access or configuration resolves it, the Bridge clears it itself. $common',
      workFailed => 'Review the failure (get_error_report) and record needs_correction when a correction is possible; ask the owner only when it is not. $common',
      automationStopped => 'Do not resume automation unless the owner asks in their own words. $common',
      _ => 'No further step is justified without the owner: do not manufacture a successor or an approval. $common',
    };
  }

  // --------------------------------------------------------------- reconcile

  /// Brings the ledger and the outbox in line with [projectId]'s persisted state. Safe to call at any time, from any
  /// trigger, any number of times: serialized per project, idempotent per occurrence.
  Future<List<String>> reconcile(String projectId) {
    final prior = _chains[projectId] ?? Future<void>.value();
    final run = prior.catchError((Object _) {}).then((_) => _reconcile(projectId));
    _chains[projectId] = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<List<String>> _reconcile(String projectId) async {
    if (_disposed) return const [];
    final current = derive(projectId);
    final now = DateTime.now().toUtc().toIso8601String();
    final bodies = <Map<String, Object?>>[];
    final fresh = <Map<String, Object?>>[];
    StateLock.run('${_ledgerPath(projectId)}.lock', () {
      final ledger = _readLedger(projectId);
      final occurrences = (ledger['occurrences'] as Map).cast<String, Object?>();
      final active = (ledger['active'] as Map).cast<String, Object?>();
      final keys = {for (final p in current) '${p['key']}'};
      var changed = false;
      // Resolved: a condition that no longer holds ends its occurrence.
      for (final k in active.keys.toList()) {
        if (!keys.contains(k)) {
          active.remove(k);
          changed = true;
          log('Stopping point for $projectId resolved: $k.');
        }
      }
      for (final p in current) {
        final key = '${p['key']}';
        var entry = (active[key] as Map?)?.cast<String, Object?>();
        if (entry == null) {
          final n = ((occurrences[key] as int?) ?? 0) + 1;
          occurrences[key] = n;
          entry = {'id': 'evt-sp-${p['kind']}-${sha8(key)}${sha8('$projectId$key').substring(0, 4)}-o$n'.replaceAll(RegExp(r'[^a-z0-9_-]'), '_'), 'occurrence': n, 'since': now, 'name': p['name']};
          active[key] = entry;
          changed = true;
          log('Stopping point for $projectId: ${p['kind']} (${entry['id']}).');
          if (desktopKinds.contains(p['kind'])) fresh.add({...p, '_event_id': entry['id'], '_since': entry['since']});
        }
        // The body is built once, at first sight of the occurrence, and stored in the ledger entry.
        if (entry['body'] == null) {
          entry['body'] = _body(p, '${entry['id']}', entry['occurrence'] as int, '${entry['since']}');
          changed = true;
        }
        bodies.add((entry['body'] as Map).cast<String, Object?>());
      }
      if (changed) {
        writeAtomic(_ledgerPath(projectId), const JsonEncoder.withIndent(' ').convert({'schema_version': 1, 'occurrences': occurrences, 'active': active}));
      }
    });
    for (final p in fresh) {
      try {
        final why = '${p['why']}';
        await desktop?.call('${p['label']}', why.length > 180 ? '${why.substring(0, 180)}…' : why);
      } on Object catch (e) {
        log('Desktop notification for ${p['kind']} of $projectId could not be sent: $e');
      }
      // A held queued request also goes to the supervisor channel as "request held" (2026-11-25), once per occurrence.
      if (p['kind'] == 'queue_waiting_for_fix' && channel != null) {
        try {
          final fix = (p['fix'] as Map?) ?? const {};
          await channel!({
            'event_id': '${p['_event_id']}-channel',
            'kind': 'request_held',
            'project': projectId,
            'queue_id': p['queue_id'],
            'title': p['title'],
            'execution_id': p['execution_id'],
            'reason': fix['reason'],
            'checks': fix['checks'],
            'action': fix['action'],
            'button': fix['button'],
            'who': fix['who'],
            'held_since': p['_since'],
            'summary_line': '${p['what']} ${fix['action'] ?? ''}'.trim(),
          });
        } on Object catch (e) {
          log('Supervisor channel event for the held request of $projectId could not be queued: $e');
        }
      }
    }
    // Offered after the ledger is committed. The outbox is idempotent per event id: an active point already queued or
    // delivered adds nothing, a subscription that appeared later still gets the point that is current.
    for (final b in bodies) {
      try {
        await outbox.enqueuePoint(b);
      } on Object catch (e) {
        log('Stopping point ${b['eventId']} could not be queued yet: $e');
      }
    }
    return [for (final b in bodies) '${b['eventId']}'];
  }

  Future<void> reconcileAll() async {
    for (final p in automation.manager.config.activeProjects) {
      await reconcile(p.id);
    }
  }

  /// Subscribes to every committed-change signal. A signal only schedules a scan of current persisted state.
  void listen() {
    void on(Stream<Object?>? s, String? Function(Object? v) project) {
      if (s == null) return;
      _subs.add(s.listen((v) {
        final id = project(v);
        if (id == null) {
          for (final p in automation.manager.config.activeProjects) {
            _schedule(p.id);
          }
        } else {
          _schedule(id);
        }
      }));
    }

    on(automation.manager.lifecycleChanges, (v) => v is Execution ? v.projectId : null);
    on(automation.changes, (v) => '$v');
    on(automation.completions?.updates, (v) => v is Map ? v['project_id'] as String? : null);
    on(center?.decisions.changes, (v) => '$v');
    on(center?.changes, (_) => null);
  }

  void _schedule(String projectId) {
    if (_disposed) return;
    _timers[projectId]?.cancel();
    _timers[projectId] = Timer(debounce, () => unawaited(reconcile(projectId)));
  }

  void dispose() {
    _disposed = true;
    for (final t in _timers.values) {
      t.cancel();
    }
    for (final s in _subs) {
      unawaited(s.cancel());
    }
  }
}
