import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../execution/manager.dart';
import '../log.dart';
import '../state_lock.dart';
import 'cancellation_recovery.dart';
import 'bridge_constants.dart';
import 'continuation.dart' show blockerActor, blockerResolvingAction;
import 'lineage.dart';
import 'decisions.dart';
import 'owner_authorizations.dart';
import 'recovery.dart';

/// Operations persistent autonomy never authorizes (named in the system
/// prompt of autonomous runs and in refusals).
const protectedOperations = [
  'approving, rejecting, correcting or deferring authoritative source facts',
  'publishing authoritative source content',
  'deploying production database migrations',
  'altering credentials or authentication security',
  'irreversible Git operations (push, reset --hard, clean, history rewrites)',
  'deleting protected material, evidence, backups or review states',
  'bypassing architectural or safety rules',
  'switching Claude Code to Anthropic API billing',
];

/// Appended to Claude Code's system prompt for autonomously started runs.
String autonomousRunPrompt() =>
    '''
This run was started under the user's persistent authorization for ROUTINE
engineering (development, bug fixes, tests, refactoring, local tools,
development builds, STATUS.md). The owner also authorized permanently, with
no fresh approval: ${routineOperations.values.map((r) => r.label).join('; ')}. Do these when the
assignment needs them; never terminate unrelated applications, processes or
user workloads. It does NOT authorize any protected operation:
${protectedOperations.join('; ')}. If the work needs one, do not
attempt or work around it: stop, finish what is safe, and state exactly
what the user must authorize. Likewise stop and report, rather than
guess, when the work needs a domain rules interpretation, source evidence
that is missing, or a judgment about a new error.

Run every test, analyzer and guard as its own plain command so the Bridge can
verify its exit status. Do not pipe or filter it (no `| grep`, `| tail`): if a
filtered view is wanted, write the full output to a file under the project
(for tests, `--file-reporter json:<file>`) and echo the command's own exit
status, or use `set -o pipefail`. Mark exploratory probes as such in your
report; they do not replace the required acceptance checks.''';

/// Appended for a continuation: what a corrective run must address, and
/// the operations denied before that it must not retry. Null when there
/// is nothing to add.
String? continuationPrompt(Map<String, Object?>? c) {
  if (c == null) return null;
  final denied = (c['excluded_denied_commands'] as List?) ?? const [];
  final experiment = c['experiment'] as Map?;
  final items = [
    for (final x in (c['unresolved_items'] as List?) ?? const [])
      '- ${(x as Map)['title']}',
    for (final x in (c['open_issues'] as List?) ?? const []) '- $x',
  ];
  final review = (c['predecessor_review'] as Map?) ?? const {};
  final parts = [
    if (experiment != null)
      'Owner-authorized bounded experiment (conduct only; result acceptance and production adoption excluded): ${jsonEncode(experiment)}. Stay within its exact baseline, cohort, settings, permitted changes, resource/retry limits and exclusions. Internal checkpoints need independent review, not renewed owner authority. A changed hypothesis or boundary requires the owner.',

    if (c['development_effort'] case final Map effort)
      'Owner-authorized development effort: ${effort['objective']}. Scope: ${effort['scope']}. Stay within this effort; protected operations retain separate authorization.',
    if (c['kind'] == 'correction')
      [
        'This is a CORRECTIVE run for ${c['predecessor']}, '
            '${review['status'] == 'reviewed' ? 'whose accepted review conflicts with the Bridge\'s verified evidence: failures it still shows as unresolved' : 'which the independent review marked needs_correction'} '
            '(that review stays as recorded). Reason: ${c['reason']}',
        if (review['note'] != null) 'Review note: ${review['note']}',
        if (items.isNotEmpty)
          'Unresolved problems from that execution:\n${items.join('\n')}',
        if (c['tests_to_rerun'] != null)
          'Tests to rerun and report exactly: ${c['tests_to_rerun']}',
        '${experiment == null ? 'Work from a changed hypothesis or fix' : 'Change the diagnosis or fix within this experiment; another hypothesis needs owner authority'}; do not repeat commands that '
            'already failed unchanged. Rerun the failing checks and report '
            'their actual results.',
      ].join('\n'),
    if ((c['owner_authorization'] as Map?) case final a?)
      'The owner explicitly authorized ${(a['operations'] as List).join(', ')} '
          'for this work (${a['id']}, ${a['granted_at']}), within this scope '
          'only: ${a['scope']}. It authorizes nothing outside that scope.',
    if (((c['excluded_decisions'] as List?) ?? const []).isNotEmpty)
      'These owner decisions are still pending. This run does not depend on '
          'them and must not perform, decide or work around their '
          'operations; they stay for the owner:\n'
          '${(c['excluded_decisions'] as List).map((d) => '- ${(d as Map)['id']}: ${d['operation']}').join('\n')}',
    if (((c['recorded_owner_choices'] as List?) ?? const []).isNotEmpty)
      'The owner has ALREADY decided these (recorded by the Bridge; do not ask for them again, and do not treat a choice as '
          'effective configuration: verify actual access or state yourself by supported means and report what you observe). '
          'A choice authorizes only its stated scope:\n'
          '${(c['recorded_owner_choices'] as List).map((d) => '- ${(d as Map)['id']}: option ${d['option_id']} (${d['option_label']}), decision version ${d['decision_version']}, selected ${d['selected_at']} via ${d['channel']}. Decision: ${d['operation']}').join('\n')}',
    if (denied.isNotEmpty)
      'The permission policy denied these in ${c['predecessor']}; they are '
          'excluded from this run. Do not retry them or reach the same '
          'effect another way:\n${denied.map((d) => '- $d').join('\n')}',
  ];
  return parts.isEmpty ? null : parts.join('\n\n');
}

/// Persistent authorization for routine engineering per project: once the
/// user enables it locally, ChatGPT may start one successor after each
/// execution it accepted, indefinitely, while every gate passes. Separate
/// from the ChatGPT handoff (delivery) and from protected operations
/// (never authorized here). Bounded batches keep their own rules.
class AutonomyControl {
  AutonomyControl(this.manager, {required this.recordOf, this.decisions});

  final ExecutionManager manager;

  /// The owner's explicit authorizations to continue after an execution
  /// they cancelled (the one transition that lifts a cancellation).
  late final CancellationRecovery recoveries = CancellationRecovery(manager);

  /// The owner's explicit authorizations of protected operations (UI,
  /// architecture, migrations, ...), each bound to an authenticated
  /// identity and a scope; valid until the owner revokes it.
  late final OwnerAuthorizations authorizations = OwnerAuthorizations(manager);

  /// The lifecycle of user decisions reviews required. When set, the gate
  /// asks it whether a decision is still unresolved instead of trusting the
  /// review's historical `user_decision_required` flag.
  final UserDecisions? decisions;

  /// The completion record (review, errors, denials) of an execution.
  final Map<String, Object?>? Function(Execution e) recordOf;

  Map<String, Object?>? _plannedAssignment(String projectId) {
    final f = File('${manager.config.stateDir}/automation/$projectId.json');
    if (!f.existsSync()) return null;
    try {
      final m = jsonDecode(f.readAsStringSync()) as Map;
      return (m['planned'] as Map?)?.cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  String _path(String projectId) =>
      '${manager.config.stateDir}/autonomy/$projectId.json';

  Map<String, Object?> read(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return {'enabled': false};
    try {
      // Removed by the owner, never to return: the corrective-cycle stop
      // (`max_unproductive_corrections`) and the daily quotas (cycles per
      // day, the usage budget, the cooldown). An old file's values are
      // ignored (and dropped at the next write).
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>()
        ..removeWhere((k, _) => removedLimits.contains(k));
    } catch (_) {
      return {
        'enabled': false,
        'error': 'unreadable autonomy file (treated as disabled)',
      };
    }
  }

  void _write(String projectId, Map<String, Object?> s) {
    final f = File(_path(projectId))..parent.createSync(recursive: true);
    final tmp = File('${f.path}.tmp')
      ..writeAsStringSync(const JsonEncoder.withIndent(' ').convert(s));
    tmp.renameSync(f.path);
  }

  bool enabled(String projectId) => read(projectId)['enabled'] == true;

  /// Settings the owner removed (2026-10-27): authorized development
  /// continues until its objective is met, a real failure needs
  /// intervention or an owner boundary is reached, never until a counter
  /// or a clock runs out.
  static const removedLimits = {
    'max_unproductive_corrections',
    'max_cycles_per_day',
    'max_estimated_usd_per_day',
    'cooldown_minutes',
  };

  Map<String, Object?> enable(
    String projectId, {
    required String by,
    int? maxTaskMinutes,
    String? objective,
    String? scope,
    String? fromExecution,
    Map<String, Object?>? expectedSettings,
  }) {
    return StateLock.run('${_path(projectId)}.lock', () {
      _checkSettings(projectId, expectedSettings);
      if (manager.config.project(projectId) == null) {
        throw ArgumentError('Unknown project "$projectId".');
      }
      final scoped =
          objective != null || scope != null || fromExecution != null;
      final root = fromExecution == null ? null : manager.get(fromExecution);
      if (scoped &&
          (objective == null ||
              objective.trim().length < 5 ||
              scope == null ||
              scope.trim().length < 20 ||
              root?.projectId != projectId)) {
        throw ArgumentError(
          'Scoped autonomy needs --objective, --scope (at least 20 characters), and --from-execution naming this project execution.',
        );
      }
      final before = read(projectId);
      final s = {
        ...before,
        'enabled': true,
        'enabled_at': before['enabled'] == true
            ? before['enabled_at']
            : DateTime.now().toUtc().toIso8601String(),
        'enabled_by': by,
        'max_task_minutes': ?maxTaskMinutes,
        if (scoped)
          'development_effort': {
            'id': 'effort_${DateTime.now().toUtc().microsecondsSinceEpoch}',
            'objective': objective!.trim(),
            'scope': scope!.trim(),
            'root_execution_id': root!.id,
            'workspace': Directory(
              manager.config.project(projectId)!.path,
            ).resolveSymbolicLinksSync(),
          },
      }..remove('disabled_at');
      _write(projectId, s);
      log('Autonomous development for $projectId enabled by $by.');
      return s;
    });
  }

  void _checkSettings(String project, Map<String, Object?>? expected) {
    Map scope(Map s) => {
      'enabled': s['enabled'],
      'development_effort': s['development_effort'],
      'max_task_minutes': s['max_task_minutes'],
    };
    if (expected != null &&
        jsonEncode(scope(expected)) != jsonEncode(scope(read(project)))) {
      throw StateError(
        'Autonomy changed while this action was waiting; refresh before acting.',
      );
    }
  }

  Map<String, Object?> disable(
    String projectId, {
    required String by,
    Map<String, Object?>? expectedSettings,
  }) {
    return StateLock.run('${_path(projectId)}.lock', () {
      _checkSettings(projectId, expectedSettings);
      final s = {
        ...read(projectId),
        'enabled': false,
        'disabled_at': DateTime.now().toUtc().toIso8601String(),
        'disabled_by': by,
      };
      _write(projectId, s);
      log('Autonomous development for $projectId disabled by $by.');
      return s;
    });
  }

  /// Records the latest continuation decision (dashboard and status).
  void decide(
    String projectId,
    String decision, {
    String? reason,
    String? execution,
  }) {
    StateLock.run('${_path(projectId)}.lock', () {
      final s = read(projectId);
      _write(projectId, {
        ...s,
        'last_decision': {
          'at': DateTime.now().toUtc().toIso8601String(),
          'decision': decision,
          'reason': ?reason,
          'execution': ?execution,
        },
        if (decision == 'continued' || decision == 'correction_started')
          'cycles_started': ((s['cycles_started'] as int?) ?? 0) + 1,
      });
    });
  }

  /// The execution a successor must follow: the newest finished execution that really ran, within the owner-authorized
  /// effort's own chain when persistent autonomy is scoped to one. Every surface (launch, handoff, status, Monitor) uses
  /// this one definition; an abandoned launch or an unrelated run never becomes the predecessor.
  Execution? head(String projectId) {
    final s = read(projectId);
    final effort = s['enabled'] == true
        ? s['development_effort'] as Map?
        : null;
    return lineageHead(
      manager,
      projectId,
      effortRootId: effort?['root_execution_id'] as String?,
    );
  }

  /// Whether the architecture hold applies to an assignment declaring [scope] after [latest]'s review: only work that
  /// performs the protected `architecture_change` operation. A concern raised without an owner decision never holds
  /// unrelated routine work. When the review raised an owner decision that is still unresolved and no assignment is
  /// declared yet (a status read), the project reports the open owner decision; any assignment that declares its scope
  /// is judged exactly (work that depends on the decision or performs the gated operation waits, routine work does not).
  /// Without a decision store there is nothing to scope the hold by, so it applies to all work.
  bool architectureConcernHolds(
    AssignmentScope? scope,
    Execution latest,
    Map review,
  ) {
    if (decisions == null) return true;
    if (scope != null) {
      return scope.protectedOperations.contains('architecture_change');
    }
    return review['user_decision_required'] == true;
  }

  /// Whether a reviewed execution with unmet acceptance still requires a
  /// separate disposition before any successor can start. An accepted review
  /// (`status == 'reviewed'`) of a diagnostic, preparation, or bounded
  /// milestone may proceed directly to the next assignment unless verified
  /// evidence conflicts with the review.
  bool needsDisposition(Execution e, Map<String, Object?> record) => false;

  /// The continuation an execution's review calls for: "next" after an
  /// accepted review, "correction" after needs_correction, null otherwise.
  String? kindFor(Execution e) {
    final review = (recordOf(e)?[BridgeKeys.review] as Map?) ?? const {};
    return switch (review[BridgeKeys.status]) {
      ReviewStatuses.reviewed =>
        evidenceConflict(e) == null
            ? ContinuationKinds.next
            : ContinuationKinds.correction,
      ReviewStatuses.needsCorrection => ContinuationKinds.correction,
      _ => null,
    };
  }

  /// Why an accepted review of [e] conflicts with the Bridge's verified
  /// evidence, or null: new unresolved failures (after every later verified
  /// pass was applied by the shared classifier) or regressions outside the
  /// verified baseline.
  String? evidenceConflict(Execution e) {
    final record = recordOf(e) ?? const {};
    if (((record[BridgeKeys.review] as Map?)?[BridgeKeys.status]) !=
        ReviewStatuses.reviewed) {
      return null;
    }
    final fresh = (record[BridgeKeys.unresolvedNew] as int?) ?? 0;
    final regressions = (record[BridgeKeys.newRegressions] as int?) ?? 0;
    if (fresh == 0 && regressions == 0) return null;
    final titles = [
      for (final x in (record['unresolved_items'] as List?) ?? const [])
        if ((x as Map)['origin'] == 'new') '${x['title']}',
    ];
    return 'the review of ${e.id} ${((record['review'] as Map?)?['acceptance_met'] == true) ? 'accepted it' : 'recorded acceptance as not met'}, but the Bridge\'s verified '
        'evidence still shows '
        '${[if (fresh > 0) '$fresh new unresolved error(s)${titles.isEmpty ? '' : ' (${titles.take(3).join('; ')})'}', if (regressions > 0) '$regressions test failure(s) outside the verified baseline'].join(' and ')}';
  }

  /// Why an autonomous successor of [follows] may not start now, or null.
  /// [kind] is "next" (after an accepted review) or "correction" (after
  /// needs_correction); [protectedExcluded] is the launch's statement that
  /// operations the permission policy denied are out of its scope.
  /// Pure check (no writes); the caller records the decision.
  String? gate(
    String projectId,
    String? follows, {
    String kind = 'next',
    bool protectedExcluded = false,
    AssignmentScope? scope,
  }) => check(
    projectId,
    follows,
    kind: kind,
    protectedExcluded: protectedExcluded,
    scope: scope,
  )?.reason;

  /// [gate] with the kind of obstacle, so every consumer (handoff, launch,
  /// status, monitor) reports the same category: see [ContinuationBlock].
  ///
  /// [scope] is what the assignment declares about itself (its protected
  /// operations, the owner authorization covering them and its dependency
  /// on each unresolved decision). Null asks whether routine work that
  /// depends on no unresolved decision may follow (status reads): an
  /// unresolved decision blocks only the operations that depend on it,
  /// never the project.
  ContinuationBlock? check(
    String projectId,
    String? follows, {
    String kind = 'next',
    bool protectedExcluded = false,
    AssignmentScope? scope,
  }) {
    ContinuationBlock block(String reason, [String code = 'prerequisite']) =>
        ContinuationBlock(code, reason);
    final s = read(projectId);
    if (s['enabled'] != true) {
      return block('autonomous development is not enabled', 'not_enabled');
    }
    final effort = s['development_effort'] as Map?;
    if (effort != null) {
      final path = manager.config.project(projectId)!.path;
      String? workspace;
      try {
        workspace = Directory(path).resolveSymbolicLinksSync();
      } on FileSystemException {
        /* Keep the effort pending until its workspace returns. */
      }
      if (workspace != effort['workspace']) {
        return block(
          'The owner-authorized effort workspace changed; review its scope before continuing. '
          'The project folder is now ${workspace ?? path} but the effort was authorized for ${effort['workspace']}. '
          'Only the owner can resolve this: re-record the development effort for the current folder in Settings, '
          'or point the project back at the authorized folder. A new proposal cannot clear it.',
          'effort_workspace',
        );
      }
      var predecessor = follows == null ? null : manager.get(follows);
      final seen = <String>{};
      while (predecessor != null &&
          predecessor.projectId == projectId &&
          seen.add(predecessor.id)) {
        if (predecessor.id == effort['root_execution_id']) break;
        predecessor = predecessor.followsExecutionId == null
            ? null
            : manager.get(predecessor.followsExecutionId!);
      }
      if (predecessor?.id != effort['root_execution_id'] ||
          predecessor?.projectId != projectId) {
        return block(
          'The next assignment is outside the owner-authorized development effort chain.',
          'effort_scope',
        );
      }
    }
    return reviewBlock(
      projectId,
      follows,
      kind: kind,
      protectedExcluded: protectedExcluded,
      scope: scope,
    );
  }

  /// [promptSha] is the exact assignment text a launch (or its status read)
  /// is judged for. A completed goal ends that line of work, but not new work
  /// proposed after it: see [newGoalProblem].
  ContinuationBlock? postReviewBlock(
    String projectId,
    Execution e, {
    String? promptSha,
  }) {
    final record = recordOf(e);
    final decision = record?['post_review'] as Map?;
    if (decision?['outcome'] == 'goal_completed' &&
        e.state == ExecutionState.completed &&
        (record?['review'] as Map?)?['status'] == 'reviewed' &&
        (record?['review'] as Map?)?['acceptance_met'] == true &&
        evidenceConflict(e) == null &&
        decision?['review_at'] == (record?['review'] as Map?)?['at'] &&
        decision?['effort_id'] ==
            (read(projectId)['development_effort'] as Map?)?['id']) {
      final held = newGoalProblem(projectId, e, decision!, promptSha);
      if (held == null) return null;
      return ContinuationBlock(
        'goal_completed',
        'The reviewer explicitly completed the development goal: ${decision['reason']} '
            'The saved assignment is held because ${held.reason}. To continue, publish the new work with '
            'propose_next_assignment (it starts a new goal; no other action is needed).',
      );
    }
    return null;
  }

  /// Why the saved plan does not start a new goal after [e]'s goal was
  /// completed ([completion] is its `goal_completed` post-review), or null
  /// when it does. A completed goal ends that line of work; work proposed after
  /// the completion is new work, owner-approved or automatic alike (the
  /// owner's rule, 2026-11-15: the reviewer that completed a goal must not be
  /// left without a way to continue). It lifts only the goal-completed hold,
  /// and only for that exact text ([promptSha] must equal the plan's sha256):
  /// the plan must still be planned, follow [e], and be published after the
  /// completion, so a plan saved before the reviewer completed the goal never
  /// outlives it. Every other gate (one successor per predecessor, scope,
  /// decisions, protected operations and their authorization, the owner's
  /// pause or stop) still applies, and the completion record is unchanged.
  ///
  /// [approvedPlan] names the plan when the owner did approve it, so a held
  /// approval is reported as such instead of as plain completion.
  ({String reason, String? approvedPlan})? newGoalProblem(
    String projectId,
    Execution e,
    Map completion,
    String? promptSha,
  ) {
    final plan = _plannedAssignment(projectId);
    final approval = plan?['approval'] as Map?;
    final approved =
        plan != null &&
        approval?['state'] == 'approved' &&
        approval?['proposal_id'] == plan['proposal_id'];
    final reason =
        plan == null ||
            plan['status'] != 'planned' ||
            plan['follows_execution_id'] != e.id
        ? 'no new assignment follows it'
        : promptSha == null || plan['sha256'] != promptSha
        ? 'the assignment text differs from the saved plan'
        : '${plan['at']}'.compareTo('${completion['at']}') <= 0
        ? 'it was published before the goal was completed'
        : null;
    if (reason == null) return null;
    return (
      reason: reason,
      approvedPlan: approved ? '${plan['proposal_id']}' : null,
    );
  }

  /// Whether the owner has already decided the judgment this exact review raised for its architecture concerns
  /// (a recorded `decided_by_user` outcome on a judgment decision bound to this execution and review). That answers the
  /// owner-judgment gate only: the review is unchanged, the choice authorizes no protected operation, and the next
  /// assignment is still judged on its own scope (a declared `architecture_change` still needs its own exact grant).
  bool architectureJudgmentDecided(Execution latest, Map review) {
    final records =
        decisions?.forExecution(latest) ?? const <Map<String, Object?>>[];
    return review['user_decision_required'] == true &&
        records.any(
          (d) =>
              d['kind'] == 'judgment' &&
              d['review_at'] == review['at'] &&
              d['state'] == 'completed' &&
              ((d['history'] as List?) ?? const []).any(
                (h) => h is Map && h['state'] == 'decided_by_user',
              ),
        );
  }

  /// Whether the owner has authorized, with a decision-scoped authorization, the one protected-operation decision this
  /// exact review raised for its architecture concern. That answers the owner-judgment hold only: it is the owner's
  /// reply to the question the review asked, so the next step is the reviewer's (save a correction proposal), not the
  /// owner's. It never approves an assignment or starts work (a decision authorization never covers a launch: any later
  /// proposal still passes [scopeBlock], its own exact approval and the protected-operation gates), and the review stays
  /// exactly as recorded. It answers nothing outside its decision: the decision must gate `architecture_change`, its
  /// authorization must be granted (not revoked or superseded) for that operation, no decision about the reviewed
  /// execution may still be unresolved (pending, deferred or rejected decisions keep the hold), and a saved proposal
  /// must be a correction of this execution whose protected operations the authorization covers.
  bool architectureDecisionAuthorized(
    String projectId,
    Execution latest,
    Map review,
    String? follows,
    String kind,
    AssignmentScope? scope,
  ) {
    if (answeringDecision(projectId, latest, review) == null) return false;
    if (scope == null) return true;
    // The launch's own facts (what it follows and what kind it is), not the declaration's defaults.
    final at = scope.at(follows: follows, kind: kind);
    return at.kind == 'correction' &&
        at.follows == latest.id &&
        at.protectedOperations.every((o) => o == 'architecture_change');
  }

  /// The decision (with its authorization id) that answers [review]'s architecture concern by a decision-scoped owner
  /// authorization, or null. Read-only; see [architectureDecisionAuthorized] for what it does and does not permit.
  ({String decisionId, String authorizationId, String operation})?
  answeringDecision(String projectId, Execution latest, Map review) {
    final all = decisions;
    if (all == null ||
        review['architecture_concerns'] != true ||
        review['user_decision_required'] != true) {
      return null;
    }
    if (all.open(projectId).any((d) => d['execution_id'] == latest.id)) {
      return null;
    }
    for (final d in all.forExecution(latest)) {
      if (d['kind'] != 'protected_operation' ||
          d['review_at'] != review['at'] ||
          d['state'] != 'authorized_by_owner' ||
          d['authorization_scope'] != null ||
          !((d['blocks'] as List?) ?? const []).contains(
            'architecture_change',
          )) {
        continue;
      }
      final grant = authorizations.forDecision(projectId, '${d['id']}');
      final operations = {
        for (final o in (grant?['operations'] as List?) ?? const []) '$o',
      };
      if (grant != null &&
          grant['state'] == 'granted' &&
          grant['kind'] == null &&
          operations.contains('architecture_change')) {
        return (
          decisionId: '${d['id']}',
          authorizationId: '${grant['id']}',
          operation: '${d['operation']}',
        );
      }
    }
    return null;
  }

  /// Whether the review's architecture concern is answered by the owner for exactly this assignment: it declares
  /// `architecture_change` on a named target, an existing owner authorization covers its exact text (first launch of
  /// the approved plan) on that same target, and no owner decision about the reviewed execution is still open. The
  /// review itself is never altered; any other assignment, target, text or an open decision keeps the hold.
  bool architectureConcernAnswered(
    String projectId,
    Execution latest,
    String? follows,
    String kind,
    AssignmentScope? scope,
  ) {
    if (scope == null ||
        !scope.protectedOperations.contains('architecture_change') ||
        scope.target == null ||
        scope.promptSha == null) {
      return false;
    }
    if (decisions?.open(projectId).any((d) => d['execution_id'] == latest.id) ??
        false) {
      return false;
    }
    final at = scope.at(follows: follows, kind: kind);
    final cover = authorizations.cover(projectId, at);
    final grant = cover.authorization;
    return cover.missing == null &&
        cover.via == 'plan' &&
        grant != null &&
        grant['kind'] == null &&
        grant['decision_id'] == null &&
        grant['plan_sha256'] == scope.promptSha &&
        sameTarget('${grant['target']}', scope.target!);
  }

  /// Evidence and owner boundaries apply to every continuation authority.
  /// An exact manual proposal approval does not override these checks.
  ContinuationBlock? reviewBlock(
    String projectId,
    String? follows, {
    String kind = 'next',
    bool protectedExcluded = false,
    AssignmentScope? scope,
  }) {
    ContinuationBlock block(String reason, [String code = 'prerequisite']) =>
        ContinuationBlock(code, reason);
    final explicitFollows = follows == null ? null : manager.get(follows);
    final latest =
        (explicitFollows != null &&
            explicitFollows.projectId == projectId &&
            explicitFollows.state == ExecutionState.cancelled)
        ? explicitFollows
        : head(projectId);
    if (latest == null) {
      return kind == 'correction'
          ? block('there is no execution to correct')
          : null; // Nothing to follow: a first cycle.
    }
    if (follows != latest.id) {
      return block(
        'an autonomous cycle must follow the latest finished execution '
        '${latest.id}${follows == null ? '' : ', not $follows'}',
      );
    }
    final successor = occupyingSuccessor(manager, latest);
    if (successor != null) {
      return block(
        '${latest.id} already has a successor (${successor.id})',
        'launched',
      );
    }
    final terminal = postReviewBlock(
      projectId,
      latest,
      promptSha: scope?.promptSha,
    );
    if (terminal != null) return terminal;
    final record = recordOf(latest) ?? const {};
    final planned = _plannedAssignment(projectId);
    final isApprovedRedirection =
        (planned != null &&
            planned['status'] == 'planned' &&
            (planned['approval'] as Map?)?['state'] == 'approved' &&
            planned['follows_execution_id'] == latest.id &&
            planned['continuation_kind'] == kind &&
            (scope?.promptSha == null ||
                scope!.promptSha == planned['sha256'])) ||
        (explicitFollows != null &&
            explicitFollows.projectId == projectId &&
            explicitFollows.state == ExecutionState.cancelled &&
            recoveries.authorizes(explicitFollows));
    final isPlannedRedirection =
        planned != null &&
        planned['status'] == 'planned' &&
        planned['is_redirection'] == true &&
        (planned['approval'] as Map?)?['state'] != 'rejected' &&
        planned['follows_execution_id'] == latest.id &&
        planned['continuation_kind'] == kind &&
        scope?.promptSha != null &&
        scope!.promptSha == planned['sha256'];
    final allowNextTransition = isApprovedRedirection || isPlannedRedirection;

    if (latest.state != ExecutionState.completed) {
      // A time limit, a failed or interrupted Claude Code process: ordinary
      // engineering, continued by a reviewed corrective cycle. The user's
      // own Stop needs their explicit recovery authorization (a separate
      // record: the cancellation itself stays as it happened);
      // authentication problems and missing evidence need them too.
      final r =
          (record['recovery'] as Map?)?.cast<String, Object?>() ??
          classifyRecovery(latest, record);
      final cancelled = r['classification'] == 'cancelled_by_user';
      // Only the owner's recovery authorization lifts their own Stop; an
      // approved proposal never does.
      if (cancelled && !recoveries.authorizes(latest)) {
        return block(
          '${latest.id} was cancelled by the owner (cancelled_by_user); that '
              'needs the user: continuing needs their explicit recovery '
              'authorization (authorize_cancelled_execution_recovery with their '
              'words). Resuming automation does not lift a cancellation',
          'owner_recovery',
        );
      }
      if (r['recoverable'] != true && !cancelled) {
        return block(
          '${latest.id} ${latest.lifecycle} (${r['classification']}: '
          '${(r['needs_user'] as List).join('; ')}); that needs the user',
        );
      }
      if (kind != 'correction' && !allowNextTransition) {
        return block(
          '${latest.id} ${latest.lifecycle} (${r['classification']}): '
          'only a corrective cycle may follow (record needs_correction, '
          'then continuation_kind "correction")',
        );
      }
    }
    final review = (record['review'] as Map?) ?? const {};
    final reviewed =
        (review['status'] == 'reviewed' ||
            review['status'] == 'needs_correction') &&
        '${review['at']}'.compareTo('${record['recorded_at'] ?? ''}') >= 0;
    if (!reviewed) {
      return block(
        '${latest.id} has not been independently reviewed '
            '(set_review_status reviewed or needs_correction)',
        'review',
      );
    }
    // An architecture concern holds only the work that performs the protected architecture operation (or, where no
    // decision store exists to scope it, everything). Work that depends on an owner judgment about it is held by that
    // decision's own dependency check below; unrelated routine work is never held by a flag.
    if (review['architecture_concerns'] == true &&
        architectureConcernHolds(scope, latest, review) &&
        !architectureJudgmentDecided(latest, review) &&
        !architectureDecisionAuthorized(
          projectId,
          latest,
          review,
          follows,
          kind,
          scope,
        ) &&
        !architectureConcernAnswered(projectId, latest, follows, kind, scope)) {
      return block(
        'the review of ${latest.id} recorded architecture concerns, '
            'which need the user before this assignment performs architecture_change',
        'owner_judgment',
      );
    }
    if (decisions == null) {
      if (review['user_decision_required'] == true) {
        return block(
          'the review of ${latest.id} says a user decision is required '
              '(protected operation, architecture or domain interpretation)',
          'protected_operation',
        );
      }
    } else if (scope != null) {
      final scoped = scopeBlock(
        projectId,
        scope.at(follows: follows, kind: kind),
      );
      if (scoped != null) return scoped;
    }
    if ((record['verification'] as Map?)?['evidence_finalized'] != true) {
      return ContinuationBlock(
        'evidence_not_finalized',
        'the evidence of ${latest.id} was not finalized (the Bridge finalizes it after the process exits; '
            'reconcile_execution_evidence re-reads retained evidence)',
        nextAction:
            'Wait for finalization, or run reconcile_execution_evidence / ./bridge review reconcile for ${latest.id}.',
      );
    }
    if (review['status'] == 'reviewed') {
      // An accepted review never erases a failure the Bridge's verified
      // evidence still shows: that is correctable engineering, continued
      // by a corrective cycle, not a question for the owner.
      final conflict = evidenceConflict(latest);
      if (kind == 'correction' && conflict == null) {
        return block(
          '${latest.id} was reviewed as accepted work; a corrective '
          'cycle needs a needs_correction review',
        );
      }
      if (needsDisposition(latest, record)) {
        return block(
          'the review of ${latest.id} did not record acceptance; record '
              'needs_correction for an actual engineering defect, append an evidence-backed valid_rejected_experiment disposition (an experiment that ran and was rejected) with record_owner_report (the Bridge first re-reads the project\'s recognized validator output and run artifacts itself; reconcile_execution_evidence previews that re-read). Never manufacture acceptance_met true',
          'review_disposition',
        );
      }
      if (conflict != null && kind != 'correction' && !allowNextTransition) {
        return block(
          '$conflict; launch a corrective cycle (continuation_kind '
              '"correction" with correction_reason) that fixes it',
          'evidence_conflict',
        );
      }
    } else {
      if (kind != 'correction' && !allowNextTransition) {
        return block(
          '${latest.id} needs correction: launch a corrective cycle '
          '(continuation_kind "correction" with correction_reason)',
        );
      }
      if (review['acceptance_met'] == true) {
        return block(
          'the review of ${latest.id} is inconsistent (needs_correction '
          'with acceptance_met true)',
        );
      }
      // No count of corrective attempts ever stops development: attempts
      // without progress are diagnostic history (unproductiveCorrections)
      // shown to the reviewer, who must change the approach; repeating an
      // identical assignment is refused (repeatsIneffective).
    }
    if (((record['denials_needing_user'] as int?) ?? 0) > 0 &&
        !protectedExcluded) {
      return block(
        '${latest.id} reached a protected step (production, credentials '
            'or irreversible Git) that needs the user; continue only with work '
            'that excludes it (protected_operations_excluded true) and never '
            'retry it',
        'protected_operation',
      );
    }
    // No daily cycle cap, usage budget or cooldown (removed by the owner):
    // nothing here counts cycles or time.
    return null;
  }

  /// The one owner-authorization check every launch passes, whatever
  /// authorizes it (an ordinary assignment, persistent autonomy, a
  /// correction, an approved batch): an unresolved decision blocks only an
  /// assignment that depends on it, and the assignment's own protected
  /// operations need an owner authorization covering exactly this work
  /// ([OwnerAuthorizations.cover]). Null when it may start.
  ContinuationBlock? scopeBlock(String projectId, AssignmentScope scope) {
    final dependency = decisions?.dependencyBlock(projectId, scope);
    if (dependency != null) {
      return ContinuationBlock(
        dependency.judgment ? 'owner_judgment' : 'protected_operation',
        dependency.reason,
      );
    }
    final cover = authorizations.cover(projectId, scope);
    if (cover.missing != null) {
      // A link to an authorization that covers nothing here is the proposer's to remove, not an owner question.
      if (scope.unusedAuthorization != null) {
        return ContinuationBlock(
          'authority_link_obsolete',
          'this assignment cannot start: ${cover.missing}',
          nextAction: blockerResolvingAction('authority_link_obsolete', authorizationId: scope.unusedAuthorization),
        );
      }
      return ContinuationBlock(
        'protected_operation',
        'this assignment cannot start: ${cover.missing}',
      );
    }
    // A correction inherits the approval only when its predecessor really
    // needs correction (the review or the Bridge's verified evidence),
    // whatever the launch calls itself.
    if (cover.via == 'correction') {
      final prev = scope.follows == null ? null : manager.get(scope.follows!);
      if (prev == null || kindFor(prev) != 'correction') {
        return ContinuationBlock(
          'protected_operation',
          'this assignment cannot start: ${scope.follows} does not need '
              'correction (its review accepted it and the verified evidence '
              'shows no failure), so this is new protected work, not a '
              'correction: it needs a new explicit approval',
        );
      }
    }
    return null;
  }

  /// The unresolved problems of an execution: bridge-verified unresolved
  /// errors plus the open issues its review listed.
  ({Set<String> keys, int count}) problems(Execution e) {
    final r = recordOf(e) ?? const {};
    final issues = [
      for (final x in (r['unresolved_items'] as List?) ?? const [])
        '${(x as Map)['key']}',
      for (final x
          in ((r['review'] as Map?)?['open_issues'] as List?) ?? const [])
        'issue:${'$x'.trim().toLowerCase()}',
    ];
    final open =
        (((r['review'] as Map?)?['open_issues'] as List?) ?? const []).length;
    return (
      keys: issues.toSet(),
      count: ((r['error_count'] as int?) ?? 0) + open,
    );
  }

  /// Consecutive corrective executions, ending at [latest], that made no
  /// measurable progress over their predecessor: nothing they inherited was
  /// resolved and the number of problems did not fall. Computed from the
  /// records, so it survives restarts; an accepted review ends the chain.
  int unproductiveCorrections(Execution latest) {
    var count = 0;
    var cur = latest;
    while (cur.launchAuthority == 'autonomous_correction' &&
        kindFor(cur) == 'correction') {
      final prev = cur.followsExecutionId == null
          ? null
          : manager.get(cur.followsExecutionId!);
      if (prev == null) break;
      final before = problems(prev);
      final after = problems(cur);
      final resolved = before.keys.difference(after.keys).isNotEmpty;
      if (resolved || after.count < before.count) break;
      count++;
      cur = prev;
    }
    return count;
  }

  /// Why the corrective assignment [promptSha] (sha256 of its text) must not
  /// run after [latest]: it is identical to an earlier corrective
  /// assignment in the chain of attempts that made no progress. Identity,
  /// not a count: any different approach may run.
  String? repeatsIneffective(Execution latest, String promptSha) {
    Execution? cur = latest;
    for (var i = unproductiveCorrections(latest); i > 0 && cur != null; i--) {
      if (cur.promptSha256 == promptSha) {
        return 'this corrective assignment is identical to ${cur.id}, which '
            'made no measurable progress; change the engineering approach '
            '(a different assignment) instead of repeating it';
      }
      final prev = cur.followsExecutionId;
      cur = prev == null ? null : manager.get(prev);
    }
    return null;
  }

  /// Counts for the dashboard.
  Map<String, Object?> status(String projectId) {
    final s = read(projectId);
    final runs = manager
        .recent(projectId, limit: null)
        .where((e) => e.launchAuthority.startsWith('autonomous'));
    final latest = head(projectId);
    final why = s['enabled'] == true
        ? check(
            projectId,
            latest?.id,
            kind: (latest == null ? null : kindFor(latest)) ?? 'next',
            protectedExcluded: false,
          )
        : null;
    return {
      ...s,
      'cycles_completed': runs
          .where((e) => e.state == ExecutionState.completed)
          .length,
      'next_cycle_kind': latest == null ? null : kindFor(latest),
      'next_cycle_blocked_because': why?.reason,
      'next_cycle_blocked_by': why?.code,
      'next_cycle_blocked_actor': why == null ? null : blockerActor(why.code),
      'next_cycle_next_action': why?.nextAction,
      'correction': latest == null ? null : correctionView(latest),
    };
  }

  /// The latest corrective chain for the dashboard: the predecessor that
  /// needs correction, its corrective successor and how far it got.
  Map<String, Object?>? correctionView(Execution latest) {
    final corrective = manager
        .recent(latest.projectId, limit: null)
        .where((e) => e.launchAuthority == 'autonomous_correction')
        .firstOrNull;
    if (corrective == null) {
      if (kindFor(latest) != 'correction') return null;
      return {
        'predecessor': latest.id,
        'predecessor_review': 'needs_correction',
        'successor': null,
        'problems': problems(latest).count,
      };
    }
    final c = corrective.continuation ?? const {};
    final prev = manager.get('${c['predecessor']}');
    final finished = !isActive(corrective.state);
    final review = (recordOf(corrective)?['review'] as Map?) ?? const {};
    final before = prev == null ? null : problems(prev);
    final after = finished ? problems(corrective) : null;
    return {
      'predecessor': c['predecessor'],
      'predecessor_review':
          ((c['predecessor_review'] as Map?) ?? const {})['status'],
      'successor': corrective.id,
      'successor_state': corrective.lifecycle,
      'objective': corrective.objective,
      'reason': c['reason'],
      'problems': [
        for (final x in (c['unresolved_items'] as List?) ?? const [])
          (x as Map)['title'],
        ...((c['open_issues'] as List?) ?? const []),
      ],
      'excluded_denied_commands': c['excluded_denied_commands'],
      'resolution': !finished
          ? 'in progress'
          : review['status'] == 'reviewed' && review['acceptance_met'] == true
          ? 'accepted by the independent review'
          : review['status'] == 'needs_correction'
          ? 'still needs correction'
          : 'awaiting independent review',
      'resolved_problems': before == null || after == null
          ? null
          : before.keys.difference(after.keys).length,
      'remaining_problems': after?.count,
      'unproductive_attempts': unproductiveCorrections(latest),
    };
  }
}

/// Why a successor may not start, with the kind of obstacle:
/// - `owner_recovery`: the owner cancelled the predecessor and has not
///   authorized recovery (CancellationRecovery);
/// - `protected_operation`: a protected step or a protected-operation
///   decision needs its own authorization;
/// - `owner_judgment`: architecture or a domain interpretation needs the
///   owner's decision;
/// - `review`: the independent review is not recorded yet;
/// - `launched`: the one successor already exists;
/// - `not_enabled`: persistent autonomy is off;
/// - `prerequisite`: any other missing prerequisite (a different review
///   outcome, evidence, authentication).
class ContinuationBlock {
  const ContinuationBlock(this.code, this.reason, {this.nextAction});
  final String code;
  final String reason;

  /// What the responsible actor must do to clear it, when the gate knows.
  final String? nextAction;

  /// The actor responsible for clearing it (the same answer on every surface).
  String? get actor => blockerActor(code);

  Map<String, Object?> toJson() => {
    'code': code,
    'reason': reason,
    'actor': actor,
    'next_action': ?nextAction,
  };

  @override
  String toString() => reason;
}
