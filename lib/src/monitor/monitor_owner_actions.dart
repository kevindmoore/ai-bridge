import 'dart:async';
import 'dart:io';
import '../errors.dart';
import '../log.dart';
import '../review/evidence_explanations.dart' show appendExplanationOnce, laterPassingChecksOfSameKind, openFailedCheck, readExplanations, verifyExplanation;
import '../review/canonical.dart';
import '../review/review_events.dart' show ReviewEventIndex;
import '../review/owner_authorizations.dart';
import '../state_lock.dart';
import 'monitor_state.dart';

/// Owner controls reuse the existing proposal, autonomy and authorization
/// stores. No MCP, model or event handler is given this mutation endpoint.
class MonitorOwnerActions {
  MonitorOwnerActions(
    this.service, {
    required this.allowLaunch,
    this.launch,
    this.launchAnswerBound = const Duration(seconds: 2),
  });

  /// How long an approval's answer waits for its launch before reporting
  /// `starting` (the launch continues in the background).
  final Duration launchAnswerBound;
  static const remoteApprovalActions = {
    'approve_proposal',
    'reject_proposal',
    'withdraw_proposal',
    'queue_request',
    'queue_cancel',
    'queue_restore',
    'queue_move',
    'mark_check_covered',
    'authorize_proposal_scope',
    'authorize_and_approve_proposal',
  };
  final MonitorService service;
  final bool allowLaunch;
  final Future<Map<String, Object?>> Function(String, Map<String, Object?>)?
  launch;
  static String version(Map s) => canonicalSha256({
    'enabled': s['enabled'],
    'development_effort': s['development_effort'],
    'max_task_minutes': s['max_task_minutes'],
  });

  String signature() => canonicalSha256([
    for (final p in service.manager.config.activeProjects)
      [
        p.id,
        (service.automation?.read(p.id)['planned'] as Map?)?['proposal_id'],
        (service.automation?.read(p.id)['planned'] as Map?)?['approval'],
        (service.automation?.read(p.id)['planned'] as Map?)?['status'],
        service.automation?.read(p.id)['queue'],
        version(service.automation?.autonomy?.read(p.id) ?? const {}),
        service.manager.agents.settings.read(p).toJson(),
        [
          for (final g in OwnerAuthorizations(service.manager).forProject(p.id))
            [g['id'], g['state']],
        ],
        [
          for (final e in service.manager.recent(p.id, limit: 100000))
            [e.id, e.lifecycle, e.heldReason],
        ],
      ],
  ]);
  int get pendingProposals => service.manager.config.activeProjects.where((p) {
    final plan = service.automation?.read(p.id)['planned'] as Map?;
    return plan?['status'] == 'planned' &&
        (plan?['approval'] as Map?)?['state'] == 'pending';
  }).length;

  List<Map<String, Object?>> overview() => [
    for (final p in service.manager.config.activeProjects) _project(p.id),
  ];

  String? _workspace(String path) {
    try {
      return Directory(path).resolveSymbolicLinksSync();
    } on FileSystemException {
      return null;
    }
  }

  Map<String, Object?> _project(String id) {
    final a = service.automation;
    final autonomy = a?.autonomy;
    final project = service.manager.config.project(id)!;
    final workspace = _workspace(project.path);
    final s = workspace == null
        ? <String, Object?>{
            'state': a?.stateOf(id),
            'continuation': {
              'state': 'blocked',
              'blocked_because':
                  'Project worktree is unavailable; activation is refused.',
            },
          }
        : a?.status(id, repository: false) ?? <String, Object?>{};
    final grants = OwnerAuthorizations(service.manager).forProject(id);
    final plan = a?.read(id)['planned'] as Map?;
    final coverage = plan == null
        ? null
        : OwnerAuthorizations(service.manager).cover(
            id,
            AssignmentScope.fromJson(
                  plan['scope'],
                  promptSha: plan['sha256'] as String?,
                )?.at(
                  follows: plan['follows_execution_id'] as String?,
                  kind: '${plan['continuation_kind']}',
                ) ??
                const AssignmentScope(),
          );
    final decisionBinding = plan == null
        ? null
        : a?.autonomy?.decisions?.decisionBindingStatus(id, plan.cast<String, Object?>());
    final settings = autonomy?.read(id) ?? <String, Object?>{'enabled': false};
    final agentDefaults = service.manager.agents.settings.read(project).toJson();
    return {
      'project': id,
      'project_name': project.name,
      'workspace': workspace,
      'automation': s,
      'autonomy': settings,
      'autonomy_version': version(settings),
      'agent_defaults': agentDefaults,
      'agent_options': service.manager.agents.describeOptionsSync(project),
      'protected_exclusions': protectedCategories.values.toList(),
      'per_task_minutes':
          settings['max_task_minutes'] ?? project.claude.maxDurationMinutes,
      'proposal_approval': plan == null
          ? null
          : {
              'proposal_id': plan['proposal_id'],
              'approval_state': (plan['approval'] as Map?)?['state'],
              'execution_state': service.manager
                  .get('${plan['execution_id']}')
                  ?.lifecycle,
              'version': canonicalSha256(plan),
              'scope_covered': coverage?.missing == null,
              'scope_missing': coverage?.missing,
              'scope_authorization_id': coverage?.authorization?['id'],
              // How a proposal that names a decision-scoped grant stands: bound, reconcilable (the Bridge binds it) or
              // excess (the precise reason), and the one actor who acts next. Never "the owner" unless an owner
              // control is actually available.
              'decision_binding': decisionBinding,
              'next': proposalNext(
                plan,
                covered: coverage?.missing == null,
                binding: decisionBinding,
                autonomous: (a?.autonomy?.read(id)['enabled'] == true),
                continuation: s['continuation'] as Map?,
              ),
              'related_permissions': [
                for (final g in grants)
                  if (((plan['scope'] as Map?)?['depends_on_decisions']
                              as List? ??
                          const [])
                      .contains(g['decision_id']))
                    {
                      'id': g['id'],
                      'decision_id': g['decision_id'],
                      'state': g['state'],
                      'scope': g['scope'],
                    },
              ],
            },
      'authorizations': [
        for (final g in grants)
          {...g, 'version': canonicalSha256(g)},
      ],
      'roots': [
        for (final e in service.manager.recent(id, limit: 100000))
          if (e.state.name == 'completed' &&
              const [
                'reviewed',
                'needs_correction',
              ].contains(service.completions?.reviewOf(e)['status']))
            {
              'id': e.id,
              'review': service.completions?.reviewOf(e)['status'],
              'objective': e.objective,
            },
      ],
    };
  }

  /// The one actor who acts next on a saved proposal, from recorded facts only (the same facts the buttons use).
  static Map<String, Object?> proposalNext(
    Map plan, {
    required bool covered,
    required Map<String, Object?>? binding,
    required bool autonomous,
    Map? continuation,
  }) {
    final approval = (plan['approval'] as Map?)?['state'];
    if (plan['status'] == 'withdrawn') {
      return {'actor': 'chatgpt', 'action': 'propose_next_assignment', 'text': 'You withdrew this assignment; it will not launch. The reviewer proposes the next one.'};
    }
    if (plan['status'] == 'launched' || plan['execution_id'] != null && plan['status'] != 'planned') {
      return {'actor': 'bridge', 'action': 'none', 'text': 'The assignment was launched; follow the execution.'};
    }
    final blockedBy = continuation?['blocked_by'] as String?;
    final blockedBecause = continuation?['blocked_because'] as String?;
    final blockedActor = continuation?['blocked_actor'] as String?;
    if (!covered && binding?['state'] == 'error' || blockedBy == 'internal_error') {
      return {
        'actor': 'bridge',
        'action': 'retry_reconciliation',
        'blocked_by': 'internal_error',
        'text': 'Blocked by an internal error in the Bridge, not by you: ${binding?['reason'] ?? blockedBecause ?? 'see continuation status'}. The Bridge retries on its next pass; no owner action is needed.',
      };
    }
    if (!covered && binding?['state'] == 'reconcilable' || blockedBy == 'approval_check') {
      return {
        'actor': 'bridge',
        'action': 'bind_decision_authorization',
        'text': 'Checking the existing approval: ${binding?['correction_of'] == null ? 'this proposal' : 'this correction of ${binding!['correction_of']}'} verifies within the owner-approved decision. The Bridge links it to this exact proposal and starts it when every other gate passes; no owner action is needed.',
      };
    }
    final unused = AssignmentScope.fromJson(plan['scope'])?.unusedAuthorization;
    if (!covered && unused != null) {
      return {
        'actor': 'chatgpt',
        'action': 'propose_next_assignment',
        'blocked_by': 'authority_link_obsolete',
        'release_owner_authorization_id': unused,
        'text': 'This proposal still names owner authorization $unused but declares no protected operation, so that approval covers nothing here. ChatGPT republishes it with release_owner_authorization_id "$unused"; as routine work it then runs under standing routine authority. You have nothing to decide.',
      };
    }
    if (!covered && binding?['state'] == 'unverifiable') {
      return {
        'actor': 'chatgpt',
        'action': 'propose_next_assignment',
        'blocked_by': 'approval_check_failed',
        'text': 'The Bridge could not verify this proposal against the existing approval: ${binding!['reason']} ChatGPT republishes a current proposal; you have nothing to decide.',
      };
    }
    if (blockedBy != null &&
        !const {
          'assignment_approval',
          'protected_operation',
          'owner_judgment',
          'owner_recovery',
          'owner_control',
        }.contains(blockedBy)) {
      return {
        'actor': blockedActor ?? 'bridge',
        'action': blockedBy,
        'blocked_by': blockedBy,
        'affected_scope': continuation?['affected_scope'],
        'resolving_action': continuation?['resolving_action'],
        'text':
            'Blocked by $blockedBy (${blockedBecause ?? 'see continuation status'}). Next action (${blockedActor ?? 'Bridge'}): ${continuation?['resolving_action'] ?? 'resolve the blocker before approving'}.',
      };
    }
    if (!covered) {
      if (binding?['state'] == 'excess') {
        return {
          'actor': 'owner',
          'action': 'authorize_and_approve_proposal',
          'scope_difference': binding!['difference'],
          'owner_decision': binding['owner_decision'],
          'text': 'This proposal goes beyond your recorded approval: ${binding['difference']}. Your decision: ${binding['owner_decision']}. Your choice: approve and start this exact assignment (records an exact authorization for this text only), or reject it so ChatGPT proposes one within the decision.',
        };
      }
      return {
        'actor': 'owner',
        'action': 'authorize_and_approve_proposal',
        'text': 'This exact assignment needs your protected-operation permission and approval to start.',
      };
    }
    if (approval == 'approved' || autonomous && plan['continuation_mode'] == 'autonomous') {
      return {'actor': 'bridge', 'action': 'launch_when_gates_pass', 'text': 'Authorization covers this exact assignment; the Bridge launches it once when every launch gate passes.'};
    }
    return {'actor': 'owner', 'action': 'approve_proposal', 'text': 'Protected scope is covered; approve starting this exact assignment.'};
  }

  Future<Map<String, Object?>> submit(
    String project,
    Map body, {
    required bool remote,
    bool owner = false,
  }) async {
    if (remote && !owner) {
      throw StateError('Server-verified owner authentication is required.');
    }
    if (remote && !remoteApprovalActions.contains(body['action'])) {
      throw StateError(
        'This operation is unavailable remotely; only exact owner decisions and assignment approvals are supported.',
      );
    }
    if (remote && body['proposal_version'] is! String) {
      throw StateError(
        'Refresh the exact proposal version before approving remotely.',
      );
    }
    final p = service.manager.config.activeProject(project);
    final a = service.automation;
    if (p == null || a == null || a.autonomy == null) {
      throw StateError('Owner automation controls are unavailable.');
    }
    final action = body['action'];
    final caller = <String, Object?>{
      'channel': 'monitor',
      'authenticated': true,
      'access': remote ? 'remote' : 'local',
    };
    final ownerName = remote
        ? 'Authenticated remote owner in the Monitor'
        : 'Authenticated local owner in the Monitor';
    final grants = OwnerAuthorizations(service.manager);
    if (action == 'authorize_proposal_scope') {
      if (remote && service.manager.config.resumeRequiresLocal) {
        throw StateError(
          'This deployment explicitly restricts protected-operation authorization to the local owner; ordinary assignment approvals remain available remotely.',
        );
      }
      if (!allowLaunch || launch == null) {
        throw StateError('Launching through the Monitor is disabled.');
      }
      final result = StateLock.run(
        '${service.manager.config.stateDir}/automation/$project.json.lock',
        () {
          final plan = _currentProposal(project, body);
          final scope =
              AssignmentScope.fromJson(
                plan['scope'],
                promptSha: plan['sha256'] as String,
              ) ??
              const AssignmentScope();
          final operations = scope.protectedOperations.toList()..sort();
          final confirmation =
              'Authorize $project ${plan['proposal_id']} SHA256 ${plan['sha256']}: ${operations.join(', ')}; target: ${scope.target}. Exact assignment only; no other protected work.';
          final existing = grants.cover(project, scope);
          if (body['confirmation'] != confirmation ||
              operations.isEmpty ||
              (scope.authorizationId != null && existing.missing == null)) {
            throw ArgumentError(
              'Confirm the exact declared protected scope; a valid covering authorization is already recorded.',
            );
          }
          final grant = existing.missing == null
              ? existing.authorization!
              : grants.grant(
                  project,
                  operations: scope.protectedOperations,
                  scope: confirmation,
                  userRequest: confirmation,
                  caller: caller,
                  by: ownerName,
                  planSha: plan['sha256'] as String,
                  objective: plan['objective'] as String?,
                  target: scope.target,
                );
          return {
            'authorization': grant,
            'authorization_state': 'granted',
            'launch_state': 'authorized',
            'launch_blocked_because':
                'No task was launched. Press Approve to approve and start this exact assignment.',
            ..._journey(true, false),
          };
        },
      );
      try {
        return {
          ...result,
          'decision_linkage': _linkDependencies(project, caller),
        };
      } on StateError catch (error) {
        return {
          ...result,
          'authorization_state': 'granted',
          'launch_state': 'blocked',
          'launch_blocked_because':
              'Protected scope is saved, but its decision dependency remains blocked: ${error.message}',
          ..._journey(true, false),
        };
      }
    }
    if (action == 'authorize_and_approve_proposal') {
      // One explicit owner confirmation naming BOTH the exact protected scope
      // and starting the exact assignment. Each half is persisted through its
      // supported path (owner authorization record, then proposal approval),
      // so a partial failure reports what is already saved and what remains.
      if (remote && service.manager.config.resumeRequiresLocal) {
        throw StateError(
          'This deployment explicitly restricts protected-operation authorization to the local owner; ordinary assignment approvals remain available remotely.',
        );
      }
      if (!allowLaunch || launch == null) {
        throw StateError('Launching through the Monitor is disabled.');
      }
      final saved = a.read(project)['planned'] as Map?;
      final recorded = saved?['approval'] as Map?;
      if (saved?['proposal_id'] == body['proposal_id'] &&
          recorded?['state'] == 'approved' &&
          body['proposal_version'] != null &&
          recorded?['request_version'] == body['proposal_version']) {
        final savedScope = AssignmentScope.fromJson(
          saved?['scope'],
          promptSha: saved?['sha256'] as String?,
        );
        if (savedScope != null &&
            body['confirmation'] ==
                _combinedConfirmation(project, saved!, savedScope)) {
          // Replay of a recorded action: never a second grant, approval or successor.
          final e = service.manager.get('${saved['execution_id']}');
          final covered = grants.cover(project, savedScope);
          final base = {
            'unchanged': true,
            'proposal_id': saved['proposal_id'],
            'approval_state': 'approved',
            'authorization_state': covered.missing == null
                ? 'granted'
                : 'missing',
            'authorization': covered.authorization,
          };
          if (e == null && saved['status'] == 'planned') {
            return {
              ...await _launch(project, '${saved['proposal_id']}', saved),
              ...base,
              ..._journey(covered.missing == null, true),
            };
          }
          return {
            ...base,
            'execution_id': e?.id,
            'launch_state': e?.lifecycle ?? 'approved',
            ..._journey(covered.missing == null, true, launched: e != null),
          };
        }
      }
      final stepOne = StateLock.run(
        '${service.manager.config.stateDir}/automation/$project.json.lock',
        () {
          final plan = _currentProposal(
            project,
            body,
            allowApproved: true,
            allowReplay: true,
          );
          final scope =
              AssignmentScope.fromJson(
                plan['scope'],
                promptSha: plan['sha256'] as String,
              ) ??
              const AssignmentScope();
          final operations = scope.protectedOperations.toList()..sort();
          // A proposal may name a decision-scoped grant it is not within (the Monitor then shows the exact excess);
          // that is the only named authorization this combined flow accepts, and it is replaced by the owner's own
          // exact plan-bound authorization recorded here.
          final existing = grants.cover(project, scope);
          final namedGrant = scope.authorizationId == null
              ? null
              : grants.forProject(project).where((g) => g['id'] == scope.authorizationId).firstOrNull;
          final namedGrantCovers = scope.authorizationId != null &&
              namedGrant != null &&
              existing.missing == null;
          if (operations.isEmpty ||
              (scope.authorizationId != null && namedGrant?['decision_id'] == null && namedGrantCovers)) {
            throw ArgumentError(
              'This assignment needs its own confirmation flow; combined authorization applies only to a plain declared protected scope without a named authorization.',
            );
          }
          final confirmation = _combinedConfirmation(project, plan, scope);
          if (body['confirmation'] != confirmation) {
            throw ArgumentError(
              'Confirm the exact declared protected scope and starting this exact assignment.',
            );
          }
          final grant = existing.missing == null
              ? existing.authorization!
              : grants.grant(
                  project,
                  operations: scope.protectedOperations,
                  scope: confirmation,
                  userRequest: confirmation,
                  caller: caller,
                  by: ownerName,
                  planSha: plan['sha256'] as String,
                  objective: plan['objective'] as String?,
                  target: scope.target,
                );
          return (plan: plan, grant: grant, confirmation: confirmation);
        },
      );
      final id = '${stepOne.plan['proposal_id']}';
      final Map approved;
      try {
        approved = a.decideProposal(
          project,
          id,
          outcome: 'approve',
          userRequest: '$ownerName confirmed: ${stepOne.confirmation}',
          caller: caller,
          requestVersion: body['proposal_version'] as String?,
        );
      } on Object catch (error) {
        final reason = error is ToolError
            ? error.message
            : error is StateError
            ? error.message
            : '$error';
        return {
          'authorization': stepOne.grant,
          'authorization_state': 'granted',
          'approval_state': 'pending',
          'proposal_id': id,
          'launch_state': 'authorized',
          'launch_blocked_because':
              'Protected-operation permission is saved. Assignment approval was not recorded ($reason). Nothing was launched; approve the assignment again after refreshing.',
          ..._journey(true, false),
        };
      }
      final launched = await _launch(project, id, approved);
      final started = launched['execution_id'] != null;
      return {
        ...launched,
        'authorization': stepOne.grant,
        'authorization_state': 'granted',
        'approval_state': 'approved',
        ..._journey(
          true,
          true,
          launched: started,
          blocked:
              (launched['launch_blocked_because'] ?? launched['launch_note'])
                  as String?,
        ),
      };
    }
    if (action == 'queue_request' ||
        action == 'queue_cancel' ||
        action == 'queue_restore' ||
        action == 'queue_move') {
      // The owner's waiting requests. Queuing, cancelling and undoing change only the queue; none
      // launches, approves or authorizes anything, and none touches the running task.
      final requestId = body['request_id'];
      if (requestId is! String || requestId.length < 8) {
        throw ArgumentError('A request id is required.');
      }
      if (action == 'queue_request') {
        if (body['confirmation'] != '$action $project' ||
            body['title'] is! String ||
            body['text'] is! String) {
          throw ArgumentError('Give the request a title and its full text.');
        }
        final entry = a.requests.enqueue(
          project,
          title: body['title'] as String,
          text: body['text'] as String,
          requestId: requestId,
          caller: caller,
        );
        return {'request': entry, 'queue_state': 'waiting'};
      }
      final queueId = body['queue_id'], version = body['proposal_version'];
      if (queueId is! String ||
          version is! String ||
          body['confirmation'] != '$action $project $queueId') {
        throw ArgumentError('Confirm the exact project and request.');
      }
      if (action == 'queue_move') {
        // Reordering changes only the order of waiting requests; nothing starts, nothing is approved.
        final to = body['to_position'];
        final moved = a.requests.move(
          project,
          queueId,
          version: version,
          requestId: requestId,
          caller: caller,
          direction: body['direction'] is String ? body['direction'] as String : null,
          toPosition: to is int ? to : null,
        );
        return {'request': moved, 'queue_state': moved['state']};
      }
      final entry = action == 'queue_cancel'
          ? a.requests.cancel(
              project,
              queueId,
              version: version,
              requestId: requestId,
              caller: caller,
            )
          : a.requests.restore(
              project,
              queueId,
              version: version,
              requestId: requestId,
              caller: caller,
            );
      return {'request': entry, 'queue_state': entry['state']};
    }
    if (action == 'mark_check_covered') {
      // "Mark as covered by the later passing check" (2026-11-24): the owner's own judgment that a failed check the Bridge
      // could not match by scope is covered by a later passing check of the same run. The Bridge picks that check itself
      // (the first later passing check of the same kind and analyzer family), records who and when as an audited
      // explanation, and re-derives the evidence. Nothing in the raw evidence or the review changes.
      final executionId = body['execution_id'], eventId = body['event_id'];
      final step = body['step'] is String && (body['step'] as String).isNotEmpty ? body['step'] as String : null;
      if (executionId is! String || eventId is! String) throw ArgumentError('Name the execution and the failed check.');
      if (body['confirmation'] != '$action $project $eventId') throw ArgumentError('Confirm the exact project and check.');
      final e = service.manager.get(executionId);
      if (e == null || e.projectId != project) throw StateError('$executionId is not an execution of $project.');
      final store = service.completions;
      if (store == null) throw StateError('Completion tracking is unavailable.');
      final prior = readExplanations(e)
          .where((x) => x['kind'] == 'owner_marked_covered' && (x['target'] as Map?)?['event_id'] == eventId && (x['target'] as Map?)?['step'] == step)
          .firstOrNull;
      if (prior != null) {
        return {'marked': true, 'already_recorded': true, 'explanation': prior, 'covered_by': prior['covered_by'], 'note': 'Already recorded; nothing changed.'};
      }
      final checks = (await service.evidence(e, service.tracker(e))).checks;
      final failed = openFailedCheck(checks, eventId, step);
      if (failed == null) throw StateError('$eventId${step == null ? '' : '/$step'} is not an open failed check of $executionId.');
      final candidates = laterPassingChecksOfSameKind(checks, failed, sameFiles: true);
      if (candidates.isEmpty) {
        throw StateError('No later check of the same kind passed in $executionId, so nothing can cover $eventId. A correction run must fix it and re-run the check as one plain command.');
      }
      final by = candidates.first;
      final draft = <String, Object?>{
        'execution_id': e.id,
        'kind': 'owner_marked_covered',
        'target': {'event_id': eventId, 'step': ?step},
        'covered_by': {'event_id': 'ev_${by['seq']}', 'step': ?by['step']},
        'marked_by': {...caller, 'who': ownerName},
        'reason': 'The owner marked this failed check as covered by the later passing check ev_${by['seq']} of the same run.',
      };
      final verdict = verifyExplanation(e, p.path, draft, checks, ReviewEventIndex(e, p.path, const [])..catchUp());
      if (verdict['valid'] != true) throw StateError('It cannot be marked: ${(verdict['problems'] as List).join(' ')} Nothing was recorded.');
      final at = DateTime.now().toUtc().toIso8601String();
      final stored = appendExplanationOnce(
        e,
        {...draft, 'id': 'expl-owner-${DateTime.now().toUtc().microsecondsSinceEpoch}', 'recorded_at': at, 'facts': verdict['facts']},
        (x) => x['kind'] == 'owner_marked_covered' && (x['target'] as Map?)?['event_id'] == eventId && (x['target'] as Map?)?['step'] == step,
      );
      if (stored.added) await store.reclassify(e, force: true);
      log('Owner marked $eventId of ${e.id} as covered by ev_${by['seq']} (${stored.added ? 'recorded' : 'already recorded'}).');
      // The held request starts without a further step (2026-11-25): the same reconciler pass, with every gate, runs now.
      final reconciler = service.reconciler;
      if (stored.added && allowLaunch && reconciler != null) {
        unawaited(reconciler.reconcile(project, trigger: 'monitor_check_cleared').then<void>((_) {}, onError: (Object err) => log('Starting the request after clearing $eventId of ${e.id} failed: $err')));
      }
      return {
        'marked': true,
        'already_recorded': !stored.added,
        'explanation': stored.record,
        'covered_by': {'event_id': 'ev_${by['seq']}', 'step': ?by['step'], 'command': by['command'], 'basis': by['basis']},
        'note': 'Recorded as your judgment, with who and when. The raw evidence and the review are unchanged.',
      };
    }
    if (action == 'withdraw_proposal') {
      final id = body['proposal_id'];
      if (id is! String ||
          body['proposal_version'] is! String ||
          body['confirmation'] != '$action $project $id') {
        throw ArgumentError('Confirm the exact project and proposal.');
      }
      final saved = a.read(project)['planned'] as Map?;
      if (saved?['proposal_id'] == id &&
          saved?['status'] == 'withdrawn' &&
          (saved?['withdrawal'] as Map?)?['request_version'] ==
              body['proposal_version']) {
        return {
          'proposal': saved,
          'launch_state': 'withdrawn',
          'unchanged': true,
        };
      }
      // Only the exact version shown, still planned and not started; a
      // stale predecessor does not prevent withdrawing.
      if (saved == null ||
          saved['proposal_id'] != id ||
          saved['status'] != 'planned' ||
          canonicalSha256(saved) != body['proposal_version']) {
        throw StateError(
          'The exact proposal changed or was already decided. Refresh before acting.',
        );
      }
      final plan = a.withdrawProposal(
        project,
        id,
        userRequest: '$ownerName confirmed $action for exact proposal $id.',
        caller: caller,
        requestVersion: body['proposal_version'] as String,
      );
      return {'proposal': plan, 'launch_state': 'withdrawn'};
    }
    if (action == 'approve_proposal' || action == 'reject_proposal') {
      if (!allowLaunch || launch == null) {
        throw StateError('Launching through the Monitor is disabled.');
      }
      final saved = a.read(project)['planned'] as Map?;
      final recorded = saved?['approval'] as Map?;
      if (saved?['proposal_id'] == body['proposal_id'] &&
          recorded?['request_version'] == body['proposal_version'] &&
          body['proposal_version'] != null &&
          body['confirmation'] == '$action $project ${body['proposal_id']}' &&
          recorded?['state'] ==
              (action == 'approve_proposal' ? 'approved' : 'rejected')) {
        final e = service.manager.get('${saved?['execution_id']}');
        if (action == 'approve_proposal' &&
            e == null &&
            saved?['status'] == 'planned') {
          return {
            ...await _launch(project, '${body['proposal_id']}', saved!),
            'unchanged': true,
          };
        }
        return {
          'proposal': saved,
          'approval_state': recorded?['state'],
          'execution_id': e?.id,
          'launch_state':
              e?.lifecycle ??
              (action == 'reject_proposal' ? 'rejected' : 'approved'),
          'unchanged': true,
        };
      }
      if (body['proposal_version'] != null) {
        _currentProposal(project, body, allowApproved: true);
      }
      final id = body['proposal_id'];
      if (id is! String || body['confirmation'] != '$action $project $id') {
        throw ArgumentError('Confirm the exact project and proposal.');
      }
      final plan = a.decideProposal(
        project,
        id,
        outcome: action == 'approve_proposal' ? 'approve' : 'reject',
        userRequest: '$ownerName confirmed $action for exact proposal $id.',
        caller: caller,
        requestVersion: body['proposal_version'] as String?,
      );
      if (action == 'reject_proposal') {
        return {'proposal': plan, 'launch_state': 'rejected'};
      }
      return _launch(project, id, plan);
    }
    if (action == 'enable_autonomy' || action == 'disable_autonomy') {
      final root = body['root_execution_id'];
      final confirmation = action == 'enable_autonomy'
          ? 'Enable scoped autonomy for $project from $root. Routine work only; protected operations remain excluded.'
          : 'Disable autonomous development for $project. Running work is not stopped.';
      if (body['confirmation'] != confirmation) {
        throw ArgumentError('Confirm the exact autonomy scope.');
      }
      final result = StateLock.run(
        '${service.manager.config.stateDir}/autonomy/$project-owner-control.lock',
        () {
          final before = a.autonomy!.read(project);
          if (body['expected_version'] != version(before)) {
            throw StateError(
              'Autonomy scope changed since it was shown. Refresh before acting.',
            );
          }
          if (action == 'disable_autonomy') {
            return a.autonomy!.disable(
              project,
              by: ownerName,
              expectedSettings: before,
            );
          }
          if (_workspace(p.path) == null ||
              body['expected_workspace'] != _workspace(p.path)) {
            throw StateError(
              'The project worktree changed since it was shown. Refresh before activating.',
            );
          }
          final e = root is String ? service.manager.get(root) : null;
          if (e == null ||
              e.projectId != project ||
              e.state.name != 'completed' ||
              !const [
                'reviewed',
                'needs_correction',
              ].contains(service.completions?.reviewOf(e)['status'])) {
            throw ArgumentError(
              'Choose a completed independently reviewed execution of this project.',
            );
          }
          if (body['objective'] is! String || body['scope'] is! String) {
            throw ArgumentError(
              'Development objective and allowed scope are required.',
            );
          }
          return a.autonomy!.enable(
            project,
            by: ownerName,
            objective: body['objective'] as String,
            scope: body['scope'] as String,
            fromExecution: root as String,
            expectedSettings: before,
          );
        },
      );
      service.manager.releaseHeld(project);
      return {
        'autonomy': result,
        'launch_state':
            'No task was created by this control. Eligible durable plans still pass every launch gate.',
      };
    }
    if (action == 'set_agent_defaults') {
      final rawAgent = body['agent'];
      if (rawAgent is! String || rawAgent.trim().isEmpty) {
        throw ArgumentError('Select an execution agent.');
      }
      final agent = rawAgent.trim().toLowerCase();
      final rawModel = body['model'];
      final model = rawModel is String && rawModel.trim().isNotEmpty
          ? rawModel.trim()
          : null;
      final rawEffort = body['effort'];
      final effort = rawEffort is String && rawEffort.trim().isNotEmpty
          ? rawEffort.trim()
          : null;
      final expectedConfirmation =
          'Set default agent for $project to $agent (model: ${model ?? 'default'}${effort != null ? ', effort: $effort' : ''}).';
      if (body['confirmation'] != expectedConfirmation) {
        throw ArgumentError(
          'Confirm the exact project, agent and model selection.',
        );
      }
      final adapter = service.manager.agents.adapterFor(agent);
      await adapter.validateSelection(p, model: model, effort: effort);
      final saved = service.manager.agents.settings.write(
        p,
        agent: agent,
        model: model,
        effort: effort,
        by: ownerName,
      );
      service.manager.releaseHeld(project);
      return {
        'agent_defaults': saved.toJson(),
        'launch_state':
            'Saved default execution agent ($agent) and model (${model ?? 'default'}) for future assignments on $project.',
      };
    }
    if (action == 'revoke_authorization') {
      final id = body['authorization_id'];
      final current = grants
          .forProject(project)
          .where((g) => g['id'] == id)
          .firstOrNull;
      if (current == null ||
          body['expected_version'] != canonicalSha256(current) ||
          body['confirmation'] !=
              'Revoke $project $id. Future dependent launches will be refused.') {
        throw StateError(
          'Authorization changed or confirmation does not match. Refresh before acting.',
        );
      }
      final grant = grants.revoke(
        project,
        '$id',
        userRequest: 'Authenticated local owner confirmed revocation of $id.',
        caller: caller,
        by: ownerName,
        expectedRecord: current,
      );
      service.manager.releaseHeld(project);
      return {
        'authorization': grant,
        'launch_state':
            'Revoked for future launches; running work is not terminated.',
      };
    }
    throw ArgumentError('Unsupported owner action.');
  }

  String _combinedConfirmation(
    String project,
    Map plan,
    AssignmentScope scope,
  ) {
    final operations = scope.protectedOperations.toList()..sort();
    return 'Authorize and approve $project ${plan['proposal_id']} SHA256 ${plan['sha256']}: ${operations.join(', ')}; target: ${scope.target}. Start this exact assignment once. No other protected work.';
  }

  /// The owner-visible journey: which confirmations are saved, which remains.
  Map<String, Object?> _journey(
    bool permission,
    bool approval, {
    bool launched = false,
    String? blocked,
  }) => {
    'completed_steps': [
      if (permission) 'protected_operation_permission',
      if (approval) 'assignment_approval',
      if (launched) 'launch',
    ],
    'remaining_step': !permission
        ? 'protected_operation_permission'
        : !approval
        ? 'assignment_approval'
        : launched
        ? null
        : 'launch',
    'remaining_detail': ?(!launched && approval && permission ? blocked : null),
  };

  Map _currentProposal(
    String project,
    Map body, {
    bool allowApproved = false,
    bool allowReplay = false,
  }) {
    final a = service.automation!;
    final plan = a.read(project)['planned'] as Map?;
    if (plan == null ||
        plan['status'] != 'planned' ||
        plan['proposal_id'] != body['proposal_id'] ||
        (canonicalSha256(plan) != body['proposal_version'] &&
            !(allowReplay &&
                (plan['approval'] as Map?)?['state'] == 'approved' &&
                (plan['approval'] as Map?)?['request_version'] != null &&
                (plan['approval'] as Map?)?['request_version'] ==
                    body['proposal_version'])) ||
        plan['workspace'] !=
            _workspace(service.manager.config.project(project)!.path) ||
        !{
          'pending',
          if (allowApproved) 'approved',
        }.contains((plan['approval'] as Map?)?['state'])) {
      throw StateError(
        'The exact proposal changed or was already decided. Refresh before acting.',
      );
    }
    if (service.manager.activeFor(project) != null) {
      throw StateError(
        'An execution is active. Refresh before authorizing this proposal.',
      );
    }
    final cont = a.continuation.evaluate(project);
    if (cont == null ||
        cont.predecessor.id != plan['follows_execution_id'] ||
        cont.review['at'] != plan['review_at'] ||
        !cont.reviewed ||
        cont.successor != null) {
      throw StateError(
        'The proposal predecessor or review is no longer current.',
      );
    }
    return plan;
  }

  Map<String, Object?>? _linkDependencies(
    String project,
    Map<String, Object?> caller,
  ) {
    final a = service.automation!, plan = a.read(project)['planned'] as Map?;
    if (plan == null) return null;
    final scope =
        AssignmentScope.fromJson(
          plan['scope'],
          promptSha: plan['sha256'] as String?,
        )?.at(
          follows: plan['follows_execution_id'] as String?,
          kind: '${plan['continuation_kind']}',
        );
    if (scope == null ||
        scope.dependsOn.isEmpty ||
        scope.protectedOperations.isEmpty) {
      return null;
    }
    final covered = OwnerAuthorizations(service.manager).cover(project, scope);
    if (covered.missing != null) throw StateError(covered.missing!);
    final decisions = a.autonomy?.decisions;
    if (decisions == null) {
      throw StateError('Decision tracking is unavailable.');
    }
    final grant = '${covered.authorization!['id']}',
        id = '${plan['proposal_id']}';
    final preview = decisions.previewAssignmentAuthorization(
      project,
      id,
      grant,
    );
    return decisions.linkAssignmentAuthorization(
      project,
      id,
      grant,
      expectedPreview: '${preview['preview_identity']}',
      auditId: 'assignment-link-$id-$grant',
      caller: caller,
    );
  }

  Future<Map<String, Object?>> _launch(
    String project,
    String id,
    Map plan,
  ) async {
    try {
      _linkDependencies(project, const {
        'channel': 'monitor',
        'authenticated': true,
        'basis': 'reuse existing exact assignment owner grant',
      });
      final reconciler = service.reconciler;
      if (reconciler != null) {
        // The approval is already saved. The owner's page is answered within
        // [launchAnswerBound]; a launch still in progress then finishes in the
        // background through the same reconciler pass (every gate applies) and
        // the page shows it on its next read.
        final pass = reconciler.reconcile(
          project,
          trigger: 'monitor_saved_assignment_approval',
        );
        final state = await pass
            .then<Map<String, Object?>?>((s) => s)
            .timeout(launchAnswerBound, onTimeout: () => null);
        if (state == null) {
          unawaited(
            pass.then<void>(
              (_) {},
              onError: (Object e) =>
                  log('Background launch of $id for $project failed: $e'),
            ),
          );
          return {
            'proposal_id': id,
            'approval_state': (plan['approval'] as Map?)?['state'],
            'launch_state': 'starting',
            'launch_note':
                'Approval saved. The Bridge is checking the launch gates and starting the assignment; this page updates when it runs.',
          };
        }
        final current = service.automation!.read(project)['planned'] as Map?;
        final e = current?['proposal_id'] == id
            ? service.manager.get('${current?['execution_id']}')
            : null;
        return {
          'proposal_id': id,
          'approval_state': (plan['approval'] as Map?)?['state'],
          'execution_id': e?.id,
          'launch_state':
              e?.lifecycle ??
              (state['state'] == 'ready' ? 'approved' : 'blocked'),
          'launch_blocked_because': e == null ? state['reason'] : null,
          'continuation': state,
        };
      }
      final result = await launch!(project, {'proposal_id': id});
      final e = service.manager.get('${result['execution_id']}');
      return {
        ...result,
        'proposal_id': id,
        'approval_state': (plan['approval'] as Map?)?['state'],
        'launch_state': e?.lifecycle ?? result['state'] ?? 'approved',
      };
    } on ToolError catch (e) {
      return {
        'proposal': plan,
        'approval_state': (plan['approval'] as Map?)?['state'],
        'launch_state': 'blocked',
        'launch_blocked_because': e.message,
      };
    } on StateError catch (e) {
      return {
        'proposal': plan,
        'approval_state': (plan['approval'] as Map?)?['state'],
        'launch_state': 'blocked',
        'launch_blocked_because': e.message,
      };
    } catch (e) {
      return {
        'proposal': plan,
        'approval_state': (plan['approval'] as Map?)?['state'],
        'launch_state': 'blocked',
        'launch_blocked_because':
            'Approval is recorded; launch could not proceed: $e',
      };
    }
  }
}
