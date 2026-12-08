import 'dart:convert';
import 'dart:io';

import '../execution/manager.dart';
import '../log.dart';
import '../security/redact.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'lineage.dart';

/// Operations that always need the owner's explicit authorization.
/// Everything else in an assignment is routine engineering that persistent
/// autonomy already authorizes.
const protectedCategories = <String, String>{
  'significant_ui_change': 'significant UI or navigation changes',
  'architecture_change': 'significant architecture changes',
  'schema_migration': 'database schema migrations',
  'production_deploy': 'production deployments or publishing',
  'source_facts':
      'changes to authoritative source content or business rules',
  'destructive_operation': 'destructive operations affecting protected data',
  'production_ai_model':
      'changes to the production AI provider or model architecture',
};

/// Why a scope naming owner authorization [id] with no protected operation cannot start, and the one supported remedy.
/// Shared by the launch gate, the continuation, the decision-binding check and the Monitor, so every surface says the same.
String unusedAuthorizationReason(String id) =>
    'it names owner authorization $id but declares no protected operation, so that authorization covers nothing here. '
    'If this assignment performs protected work, republish it declaring that work in protected_operations; if it is '
    'routine, the proposing reviewer republishes it with release_owner_authorization_id "$id" (and no '
    'owner_authorization_id), and it then runs under standing routine authority. The owner has nothing to decide';

/// What an assignment declares about itself when it is launched: the
/// protected operations it performs and their target, the owner
/// authorization covering them, and, for each unresolved owner decision,
/// whether it depends on it. The launch adds its predecessor and kind.
class AssignmentScope {
  const AssignmentScope({
    this.protectedOperations = const {},
    this.authorizationId,
    this.dependsOn = const {},
    this.independentOf = const {},
    this.target,
    this.promptSha,
    this.follows,
    this.kind = 'next',
  });

  /// Keys of [protectedCategories] the assignment performs.
  final Set<String> protectedOperations;

  /// The owner authorization that covers [protectedOperations].
  final String? authorizationId;

  /// Unresolved decisions whose outcome the assignment needs.
  final Set<String> dependsOn;

  /// Unresolved decisions the assignment does not touch (their operations
  /// are excluded from the run).
  final Set<String> independentOf;

  /// What the protected work acts on (for example "production
  /// database"), compared exactly: a successor that names another target needs
  /// a new approval.
  final String? target;

  /// sha256 of the assignment text, which binds an authorization granted
  /// for that exact planned assignment.
  final String? promptSha;

  /// The execution this launch follows, and "next" or "correction".
  final String? follows;
  final String kind;


  static AssignmentScope? fromJson(Object? j, {String? promptSha}) {
    if (j is! Map) return null;
    Set<String> set(String k) => {
      for (final x in (j[k] as List?) ?? const []) '$x',
    };
    final t = '${j['protected_target'] ?? ''}'.trim();
    return AssignmentScope(
      protectedOperations: set('protected_operations'),
      authorizationId: j['owner_authorization_id'] as String?,
      dependsOn: set('depends_on_decisions'),
      independentOf: set('independent_of_decisions'),
      target: t.isEmpty ? null : t,
      promptSha: promptSha ?? j['sha256'] as String?,
    );
  }

  /// The owner authorization this scope names although it declares nothing that authorization could cover (no
  /// protected operation), or null. Such a link is obsolete, typically carried from the protected
  /// work a routine correction follows: the launch refuses it ([OwnerAuthorizations.cover]) rather than guess, and the
  /// proposer removes it explicitly with `release_owner_authorization_id` (authority linkage, in automation.dart:
  /// omitting the id keeps the link, another id replaces it, the release removes it).
  String? get unusedAuthorization =>
      authorizationId != null && protectedOperations.isEmpty ? authorizationId : null;

  /// The launch's own facts, added to its declaration.
  AssignmentScope at({String? follows, String kind = 'next', String? sha}) =>
      AssignmentScope(
        protectedOperations: protectedOperations,
        authorizationId: authorizationId,
        dependsOn: dependsOn,
        independentOf: independentOf,
        target: target,
        promptSha: sha ?? promptSha,
        follows: follows,
        kind: kind,
      );

  /// A launch of the planned assignment's exact text: the plan's
  /// declaration stays in force, and the launch may only add to it. A
  /// launch that would weaken it (a decision both depended on and declared
  /// independent, another authorization or target) is refused
  /// (ArgumentError), never silently resolved.
  static AssignmentScope merge(AssignmentScope plan, AssignmentScope launch) {
    String? one(String what, String? a, String? b) {
      if (a != null && b != null && a != b) {
        throw ArgumentError(
          'The launch declares $what "$b", but the planned assignment '
          'declares "$a": record the changed plan with '
          'propose_next_assignment instead. No task was started.',
        );
      }
      return a ?? b;
    }

    final depends = {...plan.dependsOn, ...launch.dependsOn};
    final independent = {...plan.independentOf, ...launch.independentOf};
    final both = depends.intersection(independent);
    if (both.isNotEmpty) {
      throw ArgumentError(
        'Decision(s) ${both.join(', ')} cannot be both a dependency and '
        'independent of this assignment (the planned assignment and the '
        'launch disagree). No task was started.',
      );
    }
    return AssignmentScope(
      protectedOperations: {
        ...plan.protectedOperations,
        ...launch.protectedOperations,
      },
      authorizationId: one(
        'owner_authorization_id',
        plan.authorizationId,
        launch.authorizationId,
      ),
      dependsOn: depends,
      independentOf: independent,
      target: one('protected_target', plan.target, launch.target),
      promptSha: launch.promptSha ?? plan.promptSha,
    );
  }

  Map<String, Object?> toJson() => {
    'protected_operations': protectedOperations.toList()..sort(),
    'protected_target': target,
    'owner_authorization_id': authorizationId,
    'depends_on_decisions': dependsOn.toList()..sort(),
    'independent_of_decisions': independentOf.toList()..sort(),
  };
}

/// The owner's explicit authorizations of protected operations, each bound
/// to the authenticated identity that recorded it. An authorization is the
/// owner's approval of work; it is separate from the independent review
/// (which judges whether work met its criteria) and from the decisions
/// reviews raise.
///
/// It permits exactly the work the owner approved, never a whole category:
/// - its exact planned assignment (`plan_sha256`), once: the first
///   execution launched under it is recorded;
/// - corrective successors of the executions launched under it (verified
///   through `follows_execution_id`, the predecessor chain the Bridge
///   recorded), with the same protected target. A correction fixes the
///   approved work; anything else, including a next step or another target
///   in the same category, needs a new approval, because the Bridge cannot
///   establish that it stays within the owner's scope;
/// - or one protected decision (`decision_id`), which never covers a launch.
///
/// A changed approval of the same plan or decision is a new version that
/// supersedes the old one, so a narrowed scope can never be widened again
/// by an older record. Revoked and superseded records authorize nothing.
/// Records stay valid across sessions, conversations and restarts.
class OwnerAuthorizations {
  OwnerAuthorizations(this.manager);

  final ExecutionManager manager;

  String _path(String projectId) =>
      '${manager.config.stateDir}/decisions/$projectId-authorizations.json';

  List<Map<String, Object?>> _load(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return [];
    return [
      for (final a
          in (decodeJsonFile(f.path) as Map)['authorizations'] as List)
        (a as Map).cast<String, Object?>(),
    ];
  }

  void _save(String projectId, List<Map<String, Object?>> all) {
    final f = File(_path(projectId))..parent.createSync(recursive: true);
    File('${f.path}.tmp')
      ..writeAsStringSync(
        const JsonEncoder.withIndent(
          '  ',
        ).convert({'schema_version': 1, 'authorizations': all}),
      )
      ..renameSync(f.path);
  }

  T _locked<T>(String projectId, T Function() body) => StateLock.run(
    '${manager.config.stateDir}/decisions/$projectId-authorizations.lock',
    body,
  );

  /// Every authorization of [projectId], newest first.
  List<Map<String, Object?>> forProject(String projectId) =>
      _load(projectId).reversed.toList();

  /// Authorizations still in force.
  List<Map<String, Object?>> active(String projectId) => [
    for (final a in forProject(projectId))
      if (a['state'] == 'granted') a,
  ];

  /// The identity an authorization may be bound to, or why not: an
  /// authenticated OAuth client of this bridge (the owner consented to it
  /// with the owner passphrase), the owner's local CLI on the Mac, or the
  /// Bridge Monitor (local same-user browser or owner-passphrase relay
  /// session). Never a name or identifier taken from prompt text.
  static Map<String, Object?> identity(Map<String, Object?> caller) {
    if (caller['channel'] == 'local_cli') {
      return {'channel': 'local_cli', 'authenticated': true};
    }
    // The Bridge Monitor's Approval Center: set only by the monitor's own
    // routes, for a browser of this Mac's user (verified by its socket's
    // owner) or a relay session signed in with the owner passphrase.
    if (caller['channel'] == 'monitor' &&
        caller['authenticated'] == true &&
        (caller['access'] == 'local' || caller['access'] == 'remote')) {
      return {
        'channel': 'monitor',
        'authenticated': true,
        'access': caller['access'],
      };
    }
    final principal = caller['principal'];
    if (caller['authenticated'] != true ||
        principal is! String ||
        principal.isEmpty) {
      throw StateError(
        'No authenticated owner identity accompanies this request: an owner '
        'authorization is recorded only from an authenticated ChatGPT '
        'connection to this bridge or from ./bridge on the Mac. Nothing was '
        'recorded.',
      );
    }
    return {
      'channel': 'chatgpt',
      'authenticated': true,
      'oauth_client': caller['oauth_client'],
      'principal': principal,
    };
  }

  /// Records the owner's authorization of [operations] within [scope],
  /// quoting their words, for the exact planned assignment [planSha] (with
  /// its protected [target]) or the protected decision [decisionId]. The
  /// same approval again (same operations, plan or decision, and normalized
  /// scope) returns the record in force (`unchanged: true`); a changed one
  /// is a new version that supersedes the previous version for that plan or
  /// decision.
  Map<String, Object?> grant(
    String projectId, {
    required Set<String> operations,
    required String scope,
    required String userRequest,
    required Map<String, Object?> caller,
    required String by,
    String? planSha,
    String? objective,
    String? target,
    String? decisionId,
    String? decisionOperation,
  }) {
    final who = identity(caller);
    final unknown = operations.difference(protectedCategories.keys.toSet());
    // Bound to one protected decision, its exact operation is the target
    // and the limitation; categories are optional then.
    if ((operations.isEmpty && decisionId == null) || unknown.isNotEmpty) {
      throw ArgumentError(
        'operations must name protected categories '
        '(${protectedCategories.keys.join(', ')})'
        '${unknown.isEmpty ? '' : '; unknown: ${unknown.join(', ')}'}. '
        'Routine engineering needs no authorization.',
      );
    }
    if (planSha == null && decisionId == null) {
      throw ArgumentError(
        'An owner authorization names exactly what it approves: the planned '
        'assignment (propose_next_assignment first) or a decision_id. '
        'Nothing was recorded.',
      );
    }
    if (userRequest.trim().length < 10 || scope.trim().length < 10) {
      throw ArgumentError(
        'The owner\'s own words (user_request) and the scope are required.',
      );
    }
    return _locked(projectId, () {
      final all = _load(projectId);
      final sorted = operations.toList()..sort();
      final cleanScope = _clip(redact(normalizeScope(scope)), 2000);
      final cleanTarget = target == null || target.trim().isEmpty
          ? null
          : normalizeScope(target);
      bool sameSubject(Map<String, Object?> a) =>
          a['plan_sha256'] == planSha &&
          a['decision_id'] == decisionId;
      final same = all
          .where(
            (a) =>
                a['state'] == 'granted' &&
                sameSubject(a) &&
                jsonEncode(a['operations']) == jsonEncode(sorted) &&
                a['scope'] == cleanScope &&
                a['target'] == cleanTarget,
          )
          .firstOrNull;
      if (same != null) return {...same, 'unchanged': true};
      final now = DateTime.now().toUtc().toIso8601String();
      final id =
          'auth-$projectId-${now.replaceAll(RegExp(r'[^0-9]'), '').padRight(20, '0').substring(0, 20)}';
      // The owner changed the approval of this plan or decision: the new
      // version replaces every earlier one still in force.
      final replaced = [
        for (final old in all)
          if (old['state'] == 'granted' && sameSubject(old)) old,
      ];
      for (final old in replaced) {
        old['state'] = 'superseded';
        old['superseded_by'] = id;
        (old['history'] as List).add({
          'at': now,
          'state': 'superseded',
          'by': by,
          'superseded_by': id,
        });
      }
      final a = <String, Object?>{
        'id': id,
        'project': projectId,
        'state': 'granted',
        'operations': sorted,
        'scope': cleanScope,
        'target': cleanTarget,
        'plan_sha256': ?planSha,
        // The protected decision it authorizes, and that decision's exact
        // operation (target and limitations) as the review stated it.
        'decision_id': ?decisionId,
        'decision_operation': ?decisionOperation,
        'objective': ?(objective == null ? null : _clip(objective, 2000)),
        'supersedes': [for (final old in replaced) old['id']],
        // Executions launched under it: the lineage its corrections follow.
        'executions': <Map<String, Object?>>[],
        'granted_at': now,
        'by': by,
        'origin': who,
        'user_request': _clip(redact(userRequest.trim()), 500),
        'history': [
          {'at': now, 'state': 'granted', 'by': by, 'origin': who},
        ],
      };
      all.add(a);
      _save(projectId, all);
      log(
        'Owner authorization ${a['id']} granted (${sorted.join(', ')}) by $by'
        '${replaced.isEmpty ? '' : '; supersedes ${replaced.map((x) => x['id']).join(', ')}'}.',
      );
      return {...a, 'unchanged': false};
    });
  }

  /// Records that [executionId] was launched under authorization [id]
  /// (after [follows]): the first use of its plan, or a correction in its
  /// lineage.
  void recordUse(
    String projectId,
    String id, {
    required String executionId,
    required String? follows,
    required String via,
  }) => _locked(projectId, () {
    final all = _load(projectId);
    final a = all.where((x) => x['id'] == id).firstOrNull;
    if (a == null) return;
    final now = DateTime.now().toUtc().toIso8601String();
    ((a['executions'] as List?) ?? (a['executions'] = <Object?>[]) as List).add(
      {'id': executionId, 'follows': follows, 'via': via, 'at': now},
    );
    (a['history'] as List).add({
      'at': now,
      'state': 'used',
      'execution_id': executionId,
      'via': via,
    });
    _save(projectId, all);
    log('Owner authorization $id used by $executionId ($via).');
  });

  /// The exact plan texts [a] covers: the approved one and every edit of it the owner's approval was carried to
  /// ([carryPlan]), in order.
  static List<String> planTexts(Map a) => [
    if (a['plan_sha256'] != null) '${a['plan_sha256']}',
    for (final c in (a['carried_plans'] as List?) ?? const [])
      if (c is Map && c['plan_sha256'] != null) '${c['plan_sha256']}',
  ];

  /// Carries the owner's exact-plan authorizations of [fromSha] to its edited replacement [toSha] when the edit grows
  /// no protected scope: the same predecessor, operations within the approved ones and the same target. Only unused
  /// authorizations carry, and they stay one-shot across the edits. The grant's own scope is unchanged; the carry is
  /// an added, audited record. Returns the ids carried.
  List<String> carryPlan(
    String projectId, {
    required String fromSha,
    required String toSha,
    required String proposalId,
    required String? follows,
    required Set<String> operations,
    required String? target,
  }) => _locked(projectId, () {
    final all = _load(projectId);
    final now = DateTime.now().toUtc().toIso8601String();
    final out = <String>[];
    for (final a in all) {
      if (a['state'] != 'granted' ||
          a['decision_id'] != null ||
          a['kind'] != null ||
          !planTexts(a).contains(fromSha) ||
          planTexts(a).contains(toSha) ||
          _planRuns(a, all).isNotEmpty) {
        continue;
      }
      final granted = {for (final o in (a['operations'] as List?) ?? const []) '$o'};
      if (!granted.containsAll(operations) ||
          !sameTarget(target == null ? null : normalizeScope(target), a['target'] as String?)) {
        continue;
      }
      ((a['carried_plans'] as List?) ?? (a['carried_plans'] = <Object?>[]) as List).add({
        'plan_sha256': toSha,
        'from_plan_sha256': fromSha,
        'proposal_id': proposalId,
        'follows_execution_id': follows,
        'at': now,
        'basis': 'The owner\'s requested edit of the approved plan adds no protected operation or target.',
      });
      (a['history'] as List).add({
        'at': now,
        'state': 'carried_to_edited_plan',
        'plan_sha256': toSha,
        'from_plan_sha256': fromSha,
        'proposal_id': proposalId,
      });
      out.add('${a['id']}');
    }
    if (out.isNotEmpty) {
      _save(projectId, all);
      log('Owner authorization ${out.join(', ')} carried to edited plan $proposalId.');
    }
    return out;
  });

  /// The executions of [a]'s exact plan text launched since that plan was
  /// first approved (by any version), oldest first.
  List<String> _planRuns(
    Map<String, Object?> a,
    List<Map<String, Object?>> all,
  ) {
    final sha = a['plan_sha256'];
    if (sha == null) return const [];
    final texts = planTexts(a);
    final since = [
      for (final x in all)
        if (x['plan_sha256'] == sha) '${x['granted_at']}',
    ]..sort();
    return [
      for (final e
          in manager.recent(a['project'] as String, limit: 500).reversed)
        // A queued, cancelled-while-queued or failed-to-start launch did no work: it is not a use of the approval
        // (the exact approval stays available for the real launch). Only a run that started consumes it. A run of any
        // text the approval was carried to counts too: one approval, one run.
        if (texts.contains(e.promptSha256) &&
            didStart(e) &&
            e.createdAt.toUtc().toIso8601String().compareTo(since.first) >= 0)
          e.id,
    ];
  }

  /// The executions launched under [a] and under the versions it
  /// superseded (a narrowed re-approval keeps the work's lineage).
  Set<String> _lineage(
    Map<String, Object?> a,
    List<Map<String, Object?>> all, [
    Set<String>? seen,
  ]) {
    final visited = seen ?? <String>{};
    if (!visited.add('${a['id']}')) return const {};
    return {
      for (final x in (a['executions'] as List?) ?? const [])
        '${(x as Map)['id']}',
      for (final old in (a['supersedes'] as List?) ?? const [])
        ..._lineage(
          all.where((y) => y['id'] == old).firstOrNull ?? const {},
          all,
          visited,
        ),
    };
  }

  /// The executions launched under authorization [id] (and the versions it superseded), from its durable record.
  Set<String> lineageOf(String projectId, String id) {
    final all = forProject(projectId);
    final a = all.where((x) => x['id'] == id).firstOrNull;
    return a == null ? const {} : _lineage(a, all);
  }

  /// The owner withdraws (or denies) an authorization: every later launch
  /// that names it is refused. The record and its history stay.
  Map<String, Object?> revoke(
    String projectId,
    String id, {
    required String userRequest,
    required Map<String, Object?> caller,
    required String by,
    Map<String, Object?>? expectedRecord,
  }) {
    final who = identity(caller);
    return _locked(projectId, () {
      final all = _load(projectId);
      final a = all.where((x) => x['id'] == id).firstOrNull;
      if (a == null) {
        throw ArgumentError('Unknown authorization "$id" for $projectId.');
      }
      if (expectedRecord != null && jsonEncode(a) != jsonEncode(expectedRecord)) {
        throw StateError(
          'Authorization changed while this action was waiting; refresh before acting.',
        );
      }
      if (a['state'] == 'revoked') return {...a, 'unchanged': true};
      final now = DateTime.now().toUtc().toIso8601String();
      a['state'] = 'revoked';
      (a['history'] as List).add({
        'at': now,
        'state': 'revoked',
        'by': by,
        'origin': who,
        'user_request': _clip(redact(userRequest.trim()), 500),
      });
      _save(projectId, all);
      log('Owner authorization $id revoked by $by.');
      return {...a, 'unchanged': false};
    });
  }

  /// The latest owner authorization naming decision [decisionId], or null.
  Map<String, Object?>? forDecision(String projectId, String decisionId) =>
      forProject(
        projectId,
      ).where((a) => a['decision_id'] == decisionId).firstOrNull;

  /// A decision-scoped grant covers a launch only through an explicit, durable binding to ONE exact proposal
  /// (`bindings`, written by [bindDecisionProposal] after `Decisions.previewAssignmentAuthorization` verified the
  /// proposal lies within the decision). The binding names the proposal's sha256, what it follows, its protected
  /// target and operations; the grant covers exactly that text, once. Without a binding, or for any other text,
  /// target, operation or predecessor, it still approves the decision only.
  ({Map<String, Object?>? authorization, String? missing, String? via})
  _decisionCover(
    Map<String, Object?> a,
    AssignmentScope scope,
    Set<String> ops,
  ) {
    ({Map<String, Object?>? authorization, String? missing, String? via}) no(
      String why,
    ) => (authorization: a, missing: why, via: null);
    final sha = scope.promptSha;
    final bindings = [
      for (final b in (a['bindings'] as List?) ?? const [])
        if (b is Map && sha != null && b['plan_sha256'] == sha)
          b.cast<String, Object?>(),
    ];
    if (bindings.isEmpty) {
      return no(
        'owner authorization ${a['id']} approves decision ${a['decision_id']} only and is not yet bound to this exact '
        'proposal: the Bridge binds a proposal to it only after verifying the whole proposal lies within the decision '
        '(./bridge review reconcile-approval, which the continuation reconciler also runs); a proposal outside the '
        'decision needs its own exact owner authorization',
      );
    }
    final b = bindings.last;
    final granted = {
      for (final o in (a['operations'] as List?) ?? const []) '$o',
    };
    final bound = {
      for (final o in (b['operations'] as List?) ?? const []) '$o',
    };
    final outside = ops.difference(bound.intersection(granted));
    if (outside.isNotEmpty) {
      return no(
        'the proposal declares ${outside.join(', ')}, outside what owner authorization ${a['id']} is bound to '
        '(${bound.join(', ')}): that excess scope needs its own exact owner authorization',
      );
    }
    final declared = scope.target == null
        ? null
        : normalizeScope(scope.target!);
    if (!sameTarget(declared, b['target'] as String?)) {
      return no(
        'the proposal acts on "${declared ?? 'no named target'}", but owner authorization ${a['id']} is bound to '
        '"${b['target']}": another protected target needs its own approval',
      );
    }
    // The binding is to this exact text (sha256 above), so its continuation kind is the verified one.
    if (scope.follows != b['follows_execution_id']) {
      return no(
        'owner authorization ${a['id']} is bound to one assignment after ${b['follows_execution_id']}; this '
        '${scope.kind} assignment follows ${scope.follows}',
      );
    }
    final ran = manager
        .recent(a['project'] as String, limit: 500)
        .where(
          (e) =>
              e.promptSha256 == sha &&
              didStart(e) &&
              e.createdAt.toUtc().toIso8601String().compareTo('${b['at']}') >=
                  0,
        )
        .map((e) => e.id)
        .toList();
    if (ran.isNotEmpty) {
      return no(
        'the one assignment bound to owner authorization ${a['id']} already launched as ${ran.first}; another needs a new approval',
      );
    }
    return (authorization: a, missing: null, via: 'decision');
  }

  /// Records the verified, one-shot binding of decision grant [authorizationId] to one exact proposal. Idempotent by
  /// proposal id and plan sha256 (a retry, replay or restart adds nothing). The grant's own scope, operations,
  /// decision and history are never changed: the binding is an added, audited record.
  Map<String, Object?> bindDecisionProposal(
    String projectId,
    String authorizationId,
    Map<String, Object?> binding,
  ) => _locked(projectId, () {
    final all = _load(projectId);
    final a = all.where((x) => x['id'] == authorizationId).firstOrNull;
    if (a == null || a['decision_id'] == null) {
      throw StateError(
        'Authorization $authorizationId is not a decision grant.',
      );
    }
    if (a['state'] != 'granted') {
      throw StateError('Authorization $authorizationId is ${a['state']}.');
    }
    final existing = [
      for (final b in (a['bindings'] as List?) ?? const [])
        if (b is Map &&
            b['proposal_id'] == binding['proposal_id'] &&
            b['plan_sha256'] == binding['plan_sha256'])
          b,
    ];
    if (existing.isNotEmpty) {
      return {...existing.first.cast<String, Object?>(), 'unchanged': true};
    }
    ((a['bindings'] as List?) ?? (a['bindings'] = <Object?>[]) as List).add(
      binding,
    );
    (a['history'] as List).add({
      'at': binding['at'],
      'state': 'bound_to_proposal',
      'proposal_id': binding['proposal_id'],
      'plan_sha256': binding['plan_sha256'],
      'audit_id': binding['id'],
      'by': binding['by'],
    });
    _save(projectId, all);
    log(
      'Owner authorization $authorizationId bound to proposal ${binding['proposal_id']} (${binding['id']}).',
    );
    return {...binding, 'unchanged': false};
  });

  /// Why [scope]'s protected operations are not covered, or null, with
  /// the authorization that covers them and how (`plan` or `correction`).
  /// The authorization is the one the launch names, or the one in force
  /// for its exact text; decision authorizations never cover a launch.
  ({Map<String, Object?>? authorization, String? missing, String? via}) cover(
    String projectId,
    AssignmentScope scope,
  ) {
    ({Map<String, Object?>? authorization, String? missing, String? via}) no(
      String why, [
      Map<String, Object?>? a,
    ]) => (authorization: a, missing: why, via: null);
    final ops = scope.protectedOperations;
    final unknown = ops.difference(protectedCategories.keys.toSet());
    if (unknown.isNotEmpty) {
      return no(
        'unknown protected operation(s) ${unknown.join(', ')} (one of '
        '${protectedCategories.keys.join(', ')})',
      );
    }
    if (ops.isEmpty) {
      return scope.authorizationId == null
          ? (authorization: null, missing: null, via: null)
          : no(unusedAuthorizationReason(scope.authorizationId!));
    }
    final need =
        'it performs ${ops.map((o) => '$o (${protectedCategories[o]})').join(', ')}, '
        'which needs the owner\'s explicit authorization of exactly this '
        'work (authorize_assignment with their words, for the planned '
        'assignment)';
    final all = forProject(projectId);
    Map<String, Object?>? a;
    if (scope.authorizationId != null) {
      a = all.where((x) => x['id'] == scope.authorizationId).firstOrNull;
      if (a == null) {
        return no(
          'owner authorization ${scope.authorizationId} does not exist',
        );
      }
    } else {
      a = all
          .where(
            (x) =>
                x['state'] == 'granted' &&
                x['decision_id'] == null &&
                x['kind'] == null &&
                scope.promptSha != null &&
                planTexts(x).contains(scope.promptSha),
          )
          .firstOrNull;
      // A correction of work launched under an exact plan-bound approval is covered by that approval even when its text
      // was reworded (the approval is of the plan, its lineage and its target, never of the wording of a correction).
      if (a == null && scope.kind == 'correction' && scope.follows != null) {
        a = all
            .where(
              (x) =>
                  x['state'] == 'granted' &&
                  x['decision_id'] == null &&
                  x['kind'] == null &&
                  x['plan_sha256'] != null &&
                  {
                    ..._lineage(x, all),
                    ..._planRuns(x, all),
                  }.contains(scope.follows),
            )
            .firstOrNull;
      }
      if (a == null) return no(need);
    }
    if (a['state'] != 'granted') {
      return no(
        'owner authorization ${a['id']} is ${a['state']}'
        '${a['superseded_by'] == null ? '' : ' by ${a['superseded_by']}'}; '
        'it authorizes nothing new',
        a,
      );
    }
    if (a['decision_id'] != null) {
      final viaDecision = _decisionCover(a, scope, ops);
      if (viaDecision.missing == null) return viaDecision;
      // A proposal that names a decision grant it is not within can still be covered by the owner's own exact
      // plan-bound authorization of this text (the Monitor's "authorize and approve"): never by similarity.
      final own = all
          .where(
            (x) =>
                x['state'] == 'granted' &&
                x['decision_id'] == null &&
                x['kind'] == null &&
                scope.promptSha != null &&
                planTexts(x).contains(scope.promptSha),
          )
          .firstOrNull;
      if (own == null) return viaDecision;
      a = own;
    }
    final covered = {for (final o in (a['operations'] as List)) '$o'};
    final outside = ops.difference(covered);
    if (outside.isNotEmpty) {
      return no(
        'owner authorization ${a['id']} covers only ${covered.join(', ')}, '
        'not ${outside.join(', ')}: that needs its own authorization',
        a,
      );
    }
    final target = a['target'] as String?;
    final declared = scope.target == null
        ? null
        : normalizeScope(scope.target!);
    if (declared != null && !sameTarget(declared, target)) {
      return no(
        'it acts on "$declared", but owner authorization ${a['id']} approved '
        '${target == null ? 'no named target' : '"$target"'}: another '
        'protected target needs a new approval',
        a,
      );
    }
    // Whether the approved plan already ran is derived from the executions
    // themselves (any launch of its exact text since the plan was first
    // approved, under any version), never only from the stored list, which
    // records made before 2026-10-30 lack.
    final planRuns = _planRuns(a, all);
    if (scope.promptSha != null &&
        planTexts(a).contains(scope.promptSha) &&
        planRuns.isEmpty) {
      return (authorization: a, missing: null, via: 'plan');
    }
    final lineage = {..._lineage(a, all), ...planRuns};
    if (scope.kind == 'correction' &&
        scope.follows != null &&
        lineage.contains(scope.follows)) {
      // A correction acts on exactly the approved target: omitting it is not a way around the comparison above. (An
      // approval that named no target is matched only by a correction that names none.)
      if (!sameTarget(declared, target)) {
        return no(
          'a correction under owner authorization ${a['id']} must name the approved protected target "$target" '
          'but declared none: the Bridge cannot establish that it stays on the owner\'s target',
          a,
        );
      }
      return (authorization: a, missing: null, via: 'correction');
    }
    return no(
      'owner authorization ${a['id']} covers its approved plan '
      '(${'${a['plan_sha256']}'.substring(0, 12)}…'
      '${planRuns.isEmpty ? '' : ', already launched as ${planRuns.first}'}) '
      'and corrections that follow an execution launched under it '
      '(${lineage.isEmpty ? 'none yet' : lineage.join(', ')}); this '
      '${scope.kind == 'correction' ? 'correction follows ${scope.follows}' : '${scope.kind} assignment'} '
      'is neither, so the Bridge cannot establish that it stays within the '
      'owner\'s approval: it needs a new explicit approval',
      a,
    );
  }
}

/// Whitespace-normalized text, so the same words compare equal.
String normalizeScope(String s) => s.trim().replaceAll(RegExp(r'\s+'), ' ');

/// The identity of a protected target, free of incidental display wording: case, surrounding quotes or backticks,
/// trailing sentence punctuation and path separator style never make one target another. Different words still do.
String canonicalTarget(String s) => normalizeScope(s)
    .replaceAll('\\', '/')
    .replaceAll(RegExp(r'^[\s.;,:\x27"`]+|[\s.;,:\x27"`]+$'), '')
    .replaceAll(RegExp(r'\s+'), ' ')
    .toLowerCase();

/// Whether two recorded protected targets name the same target (both absent counts as the same).
bool sameTarget(String? a, String? b) =>
    a == null || b == null ? a == b : canonicalTarget(a) == canonicalTarget(b);

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
