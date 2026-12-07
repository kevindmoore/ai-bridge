import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../config.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../log.dart';
import '../security/redact.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'owner_authorizations.dart';
import 'canonical.dart';
import 'completion.dart' show reviewEvidenceMatches;

/// Kinds of user decision a review can require.
const decisionKinds = ['protected_operation', 'judgment'];

/// The owner's standing authorization of routine development operations
/// (2026-10-29): they never need a fresh approval. Each category names the
/// words that positively identify it in a decision's operation; anything
/// that also mentions a consequential operation ([consequentialOperation])
/// is never covered. It never covers terminating unrelated applications,
/// processes or user workloads.
final routineOperations = <String, ({String label, RegExp identifies})>{
  'tests_and_analyzers': (
    label: 'running tests and analyzers',
    identifies: _routineTests,
  ),
  'debug_builds': (
    label: 'building debug applications',
    identifies: _routineBuild,
  ),
  'project_dev_services': (
    label:
        'restarting the project\'s own development services',
    identifies: _routineDevServices,
  ),
  'local_reads_and_artifacts': (
    label:
        'reading local files and evidence, creating temporary research '
        'artifacts',
    identifies: _routineArtifacts,
  ),
  'code_and_test_corrections': (
    label: 'correcting tests and application code',
    identifies: _routineCorrections,
  ),
};

final _routineTests = RegExp(
  r'\b(tests?|analy[sz]e|analy[sz]er)\b',
  caseSensitive: false,
);
final _routineBuild = RegExp(
  r'\b(debug|development)\b.*\bbuild|\bbuild\b.*\b(debug|development)\b|\brebuild',
  caseSensitive: false,
);
final _routineDevServices = RegExp(
  r'\bdevelopment (service|server)s?\b',
  caseSensitive: false,
);
final _routineArtifacts = RegExp(
  r'\b(temporary|scratch|research artifact|read)\b',
  caseSensitive: false,
);
final _routineCorrections = RegExp(
  r'\b(fix|correct)(ion|ing)?\b',
  caseSensitive: false,
);

/// Operations that always need the owner, whatever else a decision says.
final consequentialOperation = RegExp(
  r'production|\bprod\b|deploy|publish|release|migrat|db push|supabase|'
  r'secret|credential|password|api key|security|certif|source[- ]fact|'
  r'source authority|\bgit (push|reset|clean|rebase)|force[- ]push|'
  r'\bdelet|\brm -rf|\bdrop\b|truncate|'
  r'\bkill(all)?\b|pkill|unrelated|architecture|interpretation',
  caseSensitive: false,
);

/// Decision states that still block continuation.
const unresolvedDecisionStates = {
  'pending',
  'authorized',
  'executing',
  'failed',
};

/// The lifecycle of each user decision a review required, kept apart from
/// the review itself: the review stays immutable evidence of what was known
/// when it was recorded, while the decision moves on.
///
/// A decision is raised when a review sets `user_decision_required`. Its
/// state is derived on every read from durable records, so a restart or a
/// repeated event can neither reintroduce a stale block nor clear a real
/// one:
/// - `protected_operation` (and legacy reviews without a kind): authorized
///   only by the owner's explicit, recorded authorization of exactly that
///   decision or of the exact assignment that carries it out; revoking it
///   reopens the decision.
/// - `judgment` (architecture, domain interpretation): resolved by the user's
///   recorded decision, quoted from the user.
/// A newer review of the same execution supersedes the decisions of the
/// review it replaced; `cancel` withdraws one. Only the last two are stored
/// states; everything else is evidence.
/// A saved proposal that goes beyond the owner approval it names: [difference] is what exceeds it and [ownerDecision]
/// the decision the owner actually has to make. Any other [StateError] from a binding preview means the proposal could
/// not be verified (changed, stale), which is not a question for the owner.
class ProposalScopeExcess extends StateError {
  ProposalScopeExcess(super.message, {required this.difference, required this.ownerDecision});
  final String difference;
  final String ownerDecision;
}

String _clipText(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

class UserDecisions {
  UserDecisions(this.manager, {required this.recordOf, this.configPath});

  final ExecutionManager manager;
  final Map<String, Object?>? Function(Execution e) recordOf;

  /// Where `link` records an authorization; null for read-only use.
  final String? configPath;

  BridgeConfig get config => manager.config;

  final StreamController<String> _changes = StreamController.broadcast();

  /// Project ids whose stored decisions changed (from any path: Monitor, ChatGPT tools or CLI).
  Stream<String> get changes => _changes.stream;

  /// The owner's authorizations; one naming a decision authorizes it.
  late final OwnerAuthorizations authorizations = OwnerAuthorizations(manager);

  String _path(String projectId) =>
      '${config.stateDir}/decisions/$projectId.json';

  // ---------------------------------------------------------------- store

  List<Map<String, Object?>> _load(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return [];
    return [
      for (final d
          in (decodeJsonFile(f.path) as Map)['decisions'] as List)
        (d as Map).cast<String, Object?>(),
    ];
  }

  void _save(String projectId, List<Map<String, Object?>> decisions) {
    final f = File(_path(projectId))..parent.createSync(recursive: true);
    File('${f.path}.tmp')
      ..writeAsStringSync(
        const JsonEncoder.withIndent(
          '  ',
        ).convert({'schema_version': 1, 'decisions': decisions}),
      )
      ..renameSync(f.path);
    if (!_changes.isClosed) _changes.add(projectId);
  }

  T _locked<T>(String projectId, T Function() body) =>
      StateLock.run('${config.stateDir}/decisions/$projectId.lock', body);

  /// The decision id of the review of [executionId] recorded at [reviewAt].
  static String idFor(String executionId, String reviewAt) =>
      'dec-$executionId-${reviewAt.replaceAll(RegExp(r'[^0-9]'), '').padRight(20, '0').substring(0, 20)}';

  // ---------------------------------------------------------------- sync

  /// Brings the stored decisions of [e] in line with its current review:
  /// raises the decision a review requires (once) and supersedes those of a
  /// replaced review. Idempotent.
  // The last sync of each execution is remembered with the exact facts it stood on: the review it read and the decisions
  // file it read (modification time and size). Syncing again with identical facts cannot change anything, so it is
  // skipped; any change to the review or to the file (by anyone) makes the next call do the full, locked sync.
  final _syncedAt = <String, String>{};

  String _syncFacts(Execution e, Map review) {
    final s = FileStat.statSync(_path(e.projectId));
    return '${review['at']}|${review['user_decision_required']}|${s.type == FileSystemEntityType.notFound ? 'none' : '${s.modified.microsecondsSinceEpoch}:${s.size}'}';
  }

  void _sync(Execution e) {
    final record = recordOf(e);
    final review = (record?['review'] as Map?) ?? const {};
    final reviewAt = '${review['at'] ?? ''}';
    if (_syncedAt[e.id] == _syncFacts(e, review)) return;
    _locked(e.projectId, () {
      final all = _load(e.projectId);
      var changed = false;
      final now = DateTime.now().toUtc().toIso8601String();
      for (final d in all.where((d) => d['execution_id'] == e.id)) {
        if (d['review_at'] != reviewAt &&
            (d['state'] == 'pending' || d['state'] == 'authorized_by_owner')) {
          d['state'] = 'superseded';
          (d['history'] as List).add({
            'at': now,
            'state': 'superseded',
            'basis': 'the review was replaced (review_history keeps it)',
          });
          changed = true;
        }
      }
      if (review['user_decision_required'] == true && reviewAt.isNotEmpty) {
        final id = idFor(e.id, reviewAt);
        if (!all.any((d) => d['id'] == id)) {
          final kind = review['decision_kind'] as String?;
          all.add({
            'id': id,
            'project': e.projectId,
            'execution_id': e.id,
            'review_at': reviewAt,
            'raised_at': now,
            'kind': decisionKinds.contains(kind) ? kind : 'unspecified',
            'operation':
                review['decision_operation'] ??
                review['note'] ??
                'not stated by the review',
            // The protected operations it gates (empty: not recorded, so
            // each assignment must say whether it depends on it).
            'blocks': [
              for (final b in (review['decision_blocks'] as List?) ?? const [])
                if (protectedCategories.containsKey('$b')) '$b',
            ],
            'state': 'pending',
            'history': [
              {
                'at': now,
                'state': 'pending',
                'basis': 'review of ${e.id} set user_decision_required',
              },
            ],
          });
          changed = true;
          log('User decision $id raised for ${e.id}.');
        }
      }
      if (changed) _save(e.projectId, all);
      // Recorded under the lock, after our own write, so a concurrent writer can never be mistaken for synced.
      _syncedAt[e.id] = _syncFacts(e, review);
    });
  }

  // ------------------------------------------------------------ evaluate

  /// Every decision of [e] with its current state and evidence.
  List<Map<String, Object?>> forExecution(Execution e) {
    _sync(e);
    return [
      for (final d in _load(
        e.projectId,
      ).where((d) => d['execution_id'] == e.id))
        _evaluate(d),
    ];
  }

  /// The owner's recorded option choices on decisions of [e], exactly as stored (option, label, version, time, channel,
  /// request id, scope text). A choice is consent and a technical direction only: it is not effective configuration, and
  /// a dependent run must never be asked to obtain it again.
  List<Map<String, Object?>> recordedChoices(Execution e) {
    final out = <Map<String, Object?>>[];
    for (final d in forExecution(e)) {
      if (unresolvedDecisionStates.contains(d['state'])) continue;
      final chosen = ((d['history'] as List?) ?? const []).whereType<Map>().where((h) => (h['owner_action'] as Map?)?['outcome'] == 'choose');
      if (chosen.isEmpty) continue;
      final h = chosen.last;
      final a = h['owner_action'] as Map;
      out.add({
        'id': d['id'],
        'operation': d['operation'],
        'option_id': a['option'],
        'option_label': a['option_label'],
        'decision_version': a['decision_version'],
        'selected_at': h['at'],
        'channel': (a['identity'] as Map?)?['channel'],
        'request_id': a['request_id'],
        'owner_scope': a['scope'],
      });
    }
    return out;
  }

  /// Every decision of [projectId], newest first, evaluated.
  List<Map<String, Object?>> forProject(String projectId) {
    for (final e in manager.recent(projectId, limit: 50)) {
      if (!isActive(e.state)) _sync(e);
    }
    return [for (final d in _load(projectId).reversed) _evaluate(d)];
  }

  /// The unresolved decisions of [e] itself, or null: deploying that
  /// execution's work waits for them. Launching other
  /// work uses [dependencyBlock] instead.
  String? blocker(Execution e) {
    final open = [
      for (final d in forExecution(e))
        if (unresolvedDecisionStates.contains(d['state'])) d,
    ];
    if (open.isEmpty) return null;
    return [
      for (final d in open)
        'user decision ${d['id']} is ${d['state']} (${d['kind']}): ${d['unresolved']}',
    ].join('; ');
  }

  /// The unresolved decisions of [projectId], whichever execution raised
  /// them: each keeps blocking its own operation until it is resolved,
  /// however much unrelated work continues meanwhile.
  List<Map<String, Object?>> open(String projectId) => [
    for (final d in forProject(projectId))
      if (unresolvedDecisionStates.contains(d['state'])) d,
  ];

  /// Why an assignment declaring [scope] must wait for an unresolved
  /// decision, or null. A decision blocks only what depends on it: an
  /// assignment that names it in `depends_on_decisions`, or that performs a
  /// protected operation it gates (`blocks`). When its gated operations
  /// were not recorded, a direct continuation of the execution that raised
  /// it also waits (unless it declares itself independent): the approval
  /// it asked for, or a correction of the work a judgment is about. Other
  /// work, including the next cycle after an accepted review that raised a
  /// judgment, goes ahead without a declaration (ChatGPT may hold a tool
  /// list without the scope fields), with every open decision's operation
  /// excluded from its run; protected operations still need their own
  /// authorization. The decision itself is never resolved or changed here.
  ({String reason, bool judgment})? dependencyBlock(
    String projectId,
    AssignmentScope scope,
  ) {
    final reasons = <String>[];
    var judgment = false;
    for (final stored in forProject(projectId)) {
      final d=stored;
      if(d['state']=='authorized_by_owner'&&const ['exact_assignment','experiment'].contains(d['authorization_scope'])){
        // Historical approval and candidate coverage are separate facts. Only
        // an explicit dependency requires this particular assignment grant;
        // category overlap cannot reopen an already authorized decision.
        if(scope.dependsOn.contains(d['id'])&&_assignmentGrant(d,scope:scope)==null){
          reasons.add('user decision ${d['id']} is authorized for its recorded exact assignment, but that authorization does not cover this assignment, which explicitly depends on it');
        }
        continue;
      }else if(!unresolvedDecisionStates.contains(d['state'])){continue;}
      final id = '${d['id']}';
      final blocks = {for (final b in (d['blocks'] as List?) ?? const []) '$b'};
      final overlap = blocks.intersection(scope.protectedOperations);
      final what =
          'user decision $id is ${d['state']} (${d['kind']}): ${d['unresolved']}';
      String? why;
      if (scope.dependsOn.contains(id)) {
        why = '$what; this assignment depends on it';
      } else if (overlap.isNotEmpty) {
        why =
            '$what; it gates ${overlap.join(', ')}, which this assignment '
            'performs';
      } else if (blocks.isEmpty &&
          !scope.independentOf.contains(id) &&
          scope.follows != null &&
          scope.follows == d['execution_id'] &&
          (d['kind'] != 'judgment' || scope.kind == 'correction')) {
        // Continuing the very work that raised it: an approval it asked
        // for, or a correction of the work the judgment is about. Only the
        // next cycle after an accepted review proceeds past a judgment.
        why =
            '$what; this assignment continues ${scope.follows}, which raised '
            'it${scope.kind == 'correction' ? ' (a correction of that work)' : ''}';
      }
      if (why == null) continue;
      reasons.add(why);
      judgment = judgment || d['kind'] == 'judgment';
    }
    return reasons.isEmpty
        ? null
        : (reason: reasons.join('; '), judgment: judgment);
  }

  // Assignment grants satisfy only the dependency of their exact approved plan,
  // never the whole operation or another assignment merely in the same project.
  Map<String,Object?>? _assignmentGrant(Map d,{AssignmentScope? scope}){
    for(final link in (d['assignment_authorizations'] as List? ?? const []).whereType<Map>()){
      if(link['decision_operation_sha256']!=canonicalSha256(d['operation'])||link['review_at']!=d['review_at'])continue;
      final saved=AssignmentScope.fromJson(link['scope'],promptSha:link['assignment_sha256'] as String?);
      if(saved==null)continue;
      final grant=authorizations.forProject('${d['project']}').where((g)=>g['id']==link['authorization_id']).firstOrNull;
      final operations={for(final op in (grant?['operations'] as List? ?? const []))'$op'};
      if(grant==null||grant['state']!='granted'||grant['project']!=d['project']||grant['plan_sha256']!=link['assignment_sha256']||grant['target']!=saved.target||!operations.containsAll(saved.protectedOperations))continue;
      if(scope!=null){
        final covered=authorizations.cover('${d['project']}',scope);
        if(covered.missing!=null||covered.authorization?['id']!=grant['id']||scope.target!=saved.target||!scope.dependsOn.contains(d['id'])||scope.protectedOperations.difference(saved.protectedOperations).isNotEmpty||(scope.promptSha!=link['assignment_sha256']&&!const ['correction','experiment'].contains(covered.via))||(covered.via=='plan'&&scope.follows!=link['follows_execution_id']))continue;
      }
      return {...grant,'assignment_binding':link};
    }
    return null;
  }

  /// Previews the binding of a decision-scoped owner authorization to ONE exact saved proposal, or throws the precise
  /// reason the proposal is not fully within the decision. Mechanical, exact checks only: the decision, its review and
  /// operation text, its grant, the predecessor and the proposal identity; the proposal's protected operations must be
  /// within what the decision gates and its protected target named. Nothing is inferred from similarity of wording, and
  /// any excess scope is named so the owner can authorize exactly that excess (the Monitor's exact-proposal approval).
  Map<String, Object?> _previewDecisionBinding(
    String project,
    String proposalId,
    String authorizationId,
    Map<String, Object?> plan,
    Execution predecessor,
    Map review,
    AssignmentScope scope,
    Map<String, Object?> grant,
  ) {
    final decisionId = '${grant['decision_id']}';
    if (grant['state'] != 'granted') {
      throw StateError('Owner authorization $authorizationId is ${grant['state']}; it authorizes nothing new.');
    }
    final stored = _load(project).where((d) => d['id'] == decisionId).firstOrNull;
    if (stored == null) throw StateError('Decision $decisionId is missing.');
    final d = _evaluate(stored);
    if (d['state'] != 'authorized_by_owner' || (d['owner_authorization'] as Map?)?['id'] != authorizationId) {
      throw StateError('Decision $decisionId is ${d['state']} and is not authorized by $authorizationId.');
    }
    if (d['kind'] != 'protected_operation' || grant['decision_operation'] != d['operation']) {
      throw StateError('Decision $decisionId is not the protected-operation decision owner authorization $authorizationId approved (its recorded operation text differs).');
    }
    // A correction of work launched under this grant is the same approved work: the decision stays its scope, and the
    // correction is verified against it exactly as the first assignment was (protected operations and named target).
    final lineage = authorizations.lineageOf(project, authorizationId);
    final correction = plan['continuation_kind'] == 'correction' && lineage.contains(predecessor.id);
    if (correction) {
      if (review['status'] != 'needs_correction') {
        throw StateError('${predecessor.id} was launched under owner authorization $authorizationId, but its review is ${review['status']}, not needs_correction; only a correction of it continues the approved work.');
      }
      final raised = review['decision_operation'];
      if (review['user_decision_required'] == true && raised != null && raised != d['operation']) {
        throw ProposalScopeExcess(
          'The review of ${predecessor.id} raised a new owner decision, which decision $decisionId does not cover.',
          difference: 'the review asks the owner: ${_clipText('$raised', 300)}',
          ownerDecision: 'decide the new question the review raised; the correction waits for it',
        );
      }
    } else if (lineage.isNotEmpty && plan['continuation_kind'] == 'next') {
      throw ProposalScopeExcess(
        'Decision $decisionId authorized one piece of work, already launched (${lineage.join(', ')}); this proposal is a next step after it, not a correction of it.',
        difference: 'a new next assignment after ${predecessor.id}, beyond the approved work',
        ownerDecision: 'approve this exact next assignment (Monitor: "Authorize and approve" on the proposal)',
      );
    } else if (d['execution_id'] != predecessor.id ||
        d['review_at'] != review['at'] ||
        d['operation'] != review['decision_operation']) {
      throw StateError('Decision $decisionId is not the protected-operation decision of the reviewed execution ${predecessor.id} (its recorded operation text, review or execution differs), and ${predecessor.id} was not launched under owner authorization $authorizationId.');
    }
    // The decision was raised by this very review (checked above), so the follow-on it authorizes is whatever that
    // review leads to: a correction after a failed review, the next assignment after an accepted one.
    if (!const {'correction', 'next'}.contains('${plan['continuation_kind']}')) {
      throw ProposalScopeExcess(
        'Decision $decisionId authorizes the one assignment that follows its review and its corrections; this proposal is a ${plan['continuation_kind']} assignment.',
        difference: 'a ${plan['continuation_kind']} assignment instead of the approved work or a correction of it',
        ownerDecision: 'approve this exact assignment (Monitor: "Authorize and approve" on the proposal)',
      );
    }
    final blocks = {for (final b in (d['blocks'] as List? ?? const [])) '$b'};
    final granted = {for (final o in (grant['operations'] as List? ?? const [])) '$o'};
    final ops = scope.protectedOperations;
    final excess = ops.difference(blocks.intersection(granted));
    if (excess.isNotEmpty) {
      throw ProposalScopeExcess(
        'The proposal declares ${excess.join(', ')}, which decision $decisionId does not authorize (it covers only ${blocks.join(', ')}). That excess scope needs its own exact owner authorization: in the Monitor use "Authorize and approve" on this exact proposal.',
        difference: 'adds ${excess.join(', ')}; the approval covers only ${blocks.intersection(granted).join(', ')}',
        ownerDecision: 'authorize ${excess.join(', ')} for this exact proposal (Monitor: "Authorize and approve"), or ask ChatGPT for a correction without it',
      );
    }
    if (ops.isEmpty) {
      throw StateError('The proposal declares no protected operation, so there is nothing for decision $decisionId to bind; it proceeds under its ordinary approval.');
    }
    final target = scope.target == null ? null : normalizeScope(scope.target!);
    if (target == null || target.isEmpty) {
      throw ProposalScopeExcess(
        'The proposal names no protected target; the Bridge cannot bind decision $decisionId to unbounded scope.',
        difference: 'no protected target is named, so the work is unbounded',
        ownerDecision: 'ask ChatGPT to republish the proposal naming its protected target, or approve this exact proposal',
      );
    }
    final launched = correction
        ? null
        : manager.recent(project, limit: 500).where((e) => (grant['bindings'] as List? ?? const []).whereType<Map>().any((b) => b['plan_sha256'] == e.promptSha256 && e.createdAt.toUtc().toIso8601String().compareTo('${b['at']}') >= 0)).firstOrNull;
    if (launched != null) {
      throw ProposalScopeExcess(
        'The one assignment authorized by decision $decisionId already launched as ${launched.id}; another needs its own owner approval.',
        difference: 'a second assignment after the approved one (${launched.id}) that is not a correction of it',
        ownerDecision: 'approve this exact assignment (Monitor: "Authorize and approve" on the proposal)',
      );
    }
    final body = <String, Object?>{
      'mode': 'decision_binding',
      'project': project,
      'proposal_id': proposalId,
      'proposal_version': canonicalSha256(plan),
      'assignment_sha256': plan['sha256'],
      'authorization_id': authorizationId,
      'authorization_version': canonicalSha256({...grant}..remove('bindings')..remove('history')..remove('executions')),
      'decision_id': decisionId,
      'decision_version': canonicalSha256({...d}..remove('history')..remove('proposal_bindings')..remove('assignment_authorizations')),
      'decision_operation_sha256': canonicalSha256(d['operation']),
      'scope': plan['scope'],
      'follows_execution_id': plan['follows_execution_id'],
      'review_at': plan['review_at'],
      'protected_operations': ops.toList()..sort(),
      'protected_target': target,
      'scope_comparison': {
        'decision_operation': d['operation'],
        'decision_gates': blocks.toList()..sort(),
        'proposal_objective': plan['objective'],
        'proposal_protected_target': target,
        'proposal_protected_operations': ops.toList()..sort(),
        'checked': correction
            ? 'decision and grant identity, predecessor launched under the grant and reviewed needs_correction, proposal sha256, correction kind, protected operations within the decision, named target. A routine correction of the approved work stays within it.'
            : 'decision and review identity, grant, predecessor, proposal sha256, continuation kind, protected operations within the decision, named target, one-shot. Routine engineering inside the assignment needs no protected authorization.',
        if (correction) 'correction_of': predecessor.id,
        if (correction) 'grant_lineage': lineage.toList()..sort(),
      },
      'decisions': <Object?>[],
    };
    return {...body, 'preview_identity': canonicalSha256(body)};
  }

  /// Binds decision grants to the saved proposals that explicitly name them when the whole proposal verifies; one
  /// idempotent pass for the continuation reconciler. Returns the audit ids it recorded (empty when nothing applies, the
  /// binding already exists, or the proposal is not within the decision: a proposal outside it stays blocked with the
  /// precise reason from the preview).
  List<String> autoBindDecisionProposals(String project) {
    final out = <String>[];
    String? key;
    try {
      final file = File('${config.stateDir}/automation/$project.json');
      if (!file.existsSync()) return out;
      final plan = ((jsonDecode(file.readAsStringSync()) as Map)['planned'] as Map?)?.cast<String, Object?>();
      final authId = (plan?['scope'] as Map?)?['owner_authorization_id'];
      if (plan == null || plan['status'] != 'planned' || authId is! String) return out;
      final grant = authorizations.forProject(project).where((g) => g['id'] == authId).firstOrNull;
      if (grant?['decision_id'] == null || grant!['state'] != 'granted') return out;
      if (AssignmentScope.fromJson(plan['scope'])?.unusedAuthorization != null) return out;
      final proposalId = '${plan['proposal_id']}';
      key = '$proposalId/${plan['sha256']}';
      if ((grant['bindings'] as List? ?? const []).whereType<Map>().any((b) => b['proposal_id'] == proposalId && b['plan_sha256'] == plan['sha256'])) {
        _bindFailures.remove(project);
        return out;
      }
      final preview = previewAssignmentAuthorization(project, proposalId, authId);
      final audit = 'bind-${sha256.convert(utf8.encode(canonicalSha256({'p': proposalId, 'a': authId, 's': plan['sha256']}))).toString().substring(0, 24)}';
      out.add('${linkAssignmentAuthorization(project, proposalId, authId, expectedPreview: '${preview['preview_identity']}', auditId: audit, caller: const {'channel': 'bridge_reconciler'})['audit_id']}');
      _bindFailures.remove(project);
    } on StateError catch (e) {
      // Not within the decision (or not yet verifiable): the proposal stays blocked and the Monitor shows why.
      _bindFailures.remove(project);
      log('Decision binding for $project not applied: ${e.message}');
    } catch (e) {
      // A fault of the Bridge itself (an unreadable record, a lock): reported as an internal error, never as an owner
      // question, and retried by the next reconciler pass.
      if (key != null) _bindFailures[project] = {'key': key, 'error': redact('$e'), 'at': DateTime.now().toUtc().toIso8601String()};
      log('Decision binding for $project failed (retried on the next pass): $e');
    }
    return out;
  }

  /// The last binding attempt per project that failed for a reason other than the proposal's scope (cleared when a pass
  /// binds it or finds why it cannot be bound). In memory: a restart retries from durable state.
  final Map<String, Map<String, Object?>> _bindFailures = {};

  /// Why a saved proposal naming a decision grant is or is not bound to it, for read-only display: `bound`,
  /// `reconcilable` (the preview passes; the Bridge binds it), `excess` with the precise reason, the scope `difference`
  /// and the `owner_decision` to make, `unverifiable` (changed or stale: not an owner question), or `error` (the Bridge
  /// failed to check or record it). Null when the proposal names no decision grant.
  Map<String, Object?>? decisionBindingStatus(String project, Map<String, Object?> plan) {
    final authId = (plan['scope'] as Map?)?['owner_authorization_id'];
    if (authId is! String) return null;
    final grant = authorizations.forProject(project).where((g) => g['id'] == authId).firstOrNull;
    if (grant?['decision_id'] == null) return null;
    final proposalId = '${plan['proposal_id']}';
    final base = {'authorization_id': authId, 'decision_id': grant!['decision_id'], 'proposal_id': proposalId};
    // Nothing protected to bind: the link is obsolete, and the proposer removes it (not an owner question).
    if (AssignmentScope.fromJson(plan['scope'])?.unusedAuthorization != null) {
      return {'state': 'obsolete_link', ...base, 'reason': unusedAuthorizationReason(authId)};
    }
    final bound = (grant['bindings'] as List? ?? const []).whereType<Map>().any((b) => b['proposal_id'] == proposalId && b['plan_sha256'] == plan['sha256']);
    if (bound) return {'state': 'bound', ...base};
    try {
      final preview = previewAssignmentAuthorization(project, proposalId, authId);
      final failure = _bindFailures[project];
      if (failure != null && failure['key'] == '$proposalId/${plan['sha256']}') {
        return {'state': 'error', ...base, 'reason': 'the Bridge verified this proposal within the existing approval but could not record the link (${failure['error']}, ${failure['at']}); it retries on its next pass'};
      }
      return {'state': 'reconcilable', ...base, 'preview_identity': preview['preview_identity'], 'correction_of': (preview['scope_comparison'] as Map?)?['correction_of']};
    } on ProposalScopeExcess catch (e) {
      return {'state': 'excess', ...base, 'reason': e.message, 'difference': e.difference, 'owner_decision': e.ownerDecision};
    } on StateError catch (e) {
      return {'state': 'unverifiable', ...base, 'reason': e.message};
    } catch (e) {
      return {'state': 'error', ...base, 'reason': 'the Bridge could not check the existing approval: ${redact('$e')}'};
    }
  }


  Map<String,Object?> previewAssignmentAuthorization(String project,String proposalId,String authorizationId){
    final file=File('${config.stateDir}/automation/$project.json');
    final plan=Map<String,Object?>.from((jsonDecode(file.readAsStringSync()) as Map)['planned'] as Map? ?? const {});
    final p=config.project(project);final predecessor=manager.get('${plan['follows_execution_id']}');
    if(p==null||plan['project']!=project||plan['proposal_id']!=proposalId||plan['status']!='planned'||manager.activeFor(project)!=null||predecessor==null||manager.recent(project,limit:100000).firstOrNull?.id!=predecessor.id||manager.recent(project,limit:100000).any((e)=>e.followsExecutionId==predecessor.id))throw StateError('The exact planned assignment changed, has a successor or is active.');
    if(plan['workspace']!=Directory(p.path).resolveSymbolicLinksSync()||plan['sha256']!=sha256.convert(utf8.encode('${plan['assignment']}')).toString())throw StateError('Project/worktree or assignment hash does not match.');
    final record=recordOf.call(predecessor)??const <String,Object?>{},review=record['review'] as Map? ?? const {};
    if(review['at']!=plan['review_at']||!reviewEvidenceMatches(predecessor,record,plan['review_evidence_identity']))throw StateError('The predecessor review or evidence changed.');
    final scope=AssignmentScope.fromJson(plan['scope'],promptSha:plan['sha256'] as String)!.at(follows:plan['follows_execution_id'] as String?,kind:'${plan['continuation_kind']}');
    final named=authorizations.forProject(project).where((g)=>g['id']==authorizationId).firstOrNull;
    if(named?['decision_id']!=null)return _previewDecisionBinding(project,proposalId,authorizationId,plan,predecessor,review,scope,named!);
    final cover=authorizations.cover(project,scope);final grant=cover.authorization;
    if(cover.missing!=null||grant?['id']!=authorizationId||grant?['plan_sha256']!=plan['sha256']||grant?['target']!=scope.target)throw StateError('The recorded authorization does not exactly cover this proposal: ${cover.missing??'authorization identity or target differs'}.');
    final decisions=<Map<String,Object?>>[];
    for(final id in scope.dependsOn){
      final d=_load(project).where((d)=>d['id']==id).firstOrNull;
      if(d==null)throw StateError('Dependent decision $id is missing.');
      if(d['kind']!='protected_operation')continue;
      final blocks={for(final b in (d['blocks'] as List? ?? const []))'$b'};
      if(review['user_decision_required']!=true||review['decision_kind']!='protected_operation'||canonicalSha256((blocks.toList()..sort()))!=canonicalSha256(((review['decision_blocks'] as List? ?? const []).map((b)=>'$b').toList()..sort()))||d['execution_id']!=predecessor.id||d['review_at']!=review['at']||d['operation']!=review['decision_operation']||d['state']!='pending'||blocks.isEmpty||!scope.protectedOperations.containsAll(blocks))throw StateError('Decision $id does not match this exact reviewed operation and protected scope.');
      decisions.add({'id':id,'version':canonicalSha256(d),'decision_operation_sha256':canonicalSha256(d['operation'])});
    }
    final body=<String,Object?>{'project':project,'proposal_id':proposalId,'proposal_version':canonicalSha256(plan),'assignment_sha256':plan['sha256'],'authorization_id':authorizationId,'authorization_version':canonicalSha256(grant),'scope':plan['scope'],'follows_execution_id':plan['follows_execution_id'],'review_at':plan['review_at'],'decisions':decisions};
    return {...body,'preview_identity':canonicalSha256(body)};
  }

  Map<String,Object?> linkAssignmentAuthorization(String project,String proposalId,String authorizationId,{required String expectedPreview,required String auditId,required Map<String,Object?> caller})=>StateLock.run('${config.stateDir}/automation/$project.json.lock',()=>_locked(project,(){
    if(auditId.trim().isEmpty)throw StateError('A reconciliation audit id is required.');
    final existing=_load(project).expand((d)=>(d['assignment_authorizations'] as List? ?? const []).whereType<Map>()).where((l)=>l['id']==auditId).firstOrNull;
    if(existing!=null){if(existing['proposal_id']!=proposalId||existing['authorization_id']!=authorizationId||(existing['preview_identity']!=expectedPreview&&previewAssignmentAuthorization(project,proposalId,authorizationId)['preview_identity']!=expectedPreview))throw StateError('This audit identity belongs to another linkage.');return {'project':project,'proposal_id':proposalId,'authorization_id':authorizationId,'audit_id':auditId,'unchanged':true};}
    final preview=previewAssignmentAuthorization(project,proposalId,authorizationId);
    if(preview['preview_identity']!=expectedPreview)throw StateError('Approval, decision or proposal changed; preview the linkage again.');
    if(preview['mode']=='decision_binding'){
      final at=DateTime.now().toUtc().toIso8601String();
      final binding=<String,Object?>{'id':auditId,'proposal_id':proposalId,'plan_sha256':preview['assignment_sha256'],'follows_execution_id':preview['follows_execution_id'],'review_at':preview['review_at'],'decision_id':preview['decision_id'],'decision_version':preview['decision_version'],'decision_operation_sha256':preview['decision_operation_sha256'],'operations':preview['protected_operations'],'target':preview['protected_target'],'preview_identity':expectedPreview,'proposal_version':preview['proposal_version'],'authorization_version':preview['authorization_version'],'at':at,'by':caller,'basis':'The whole proposal verified within the owner-approved decision (decision, review, operation text, predecessor, sha256, continuation kind, protected operations and target); one assignment, once. No new approval was inferred or recorded.'};
      final bound=authorizations.bindDecisionProposal(project,authorizationId,binding);
      final all=_load(project);final d=all.where((d)=>d['id']==preview['decision_id']).firstOrNull;
      if(d!=null&&bound['unchanged']!=true){
        d['history']=[...(d['history'] as List? ?? const []),{'at':at,'event':'proposal bound to decision authorization','binding':binding}];
        d['proposal_bindings']=[...(d['proposal_bindings'] as List? ?? const []),binding];
        _save(project,all);
      }
      return {'project':project,'proposal_id':proposalId,'authorization_id':authorizationId,'audit_id':bound['id'],'mode':'decision_binding','unchanged':bound['unchanged']==true,'linked_decisions':[preview['decision_id']]};
    }
    final all=_load(project);var changed=false;
    for(final item in (preview['decisions'] as List).cast<Map>()){
      final d=all.singleWhere((d)=>d['id']==item['id']);
      final links=(d['assignment_authorizations'] as List? ?? const []).whereType<Map>().toList();
      if(links.any((l)=>l['authorization_id']==authorizationId&&l['proposal_id']==proposalId))continue;
      final link={'id':auditId,'preview_identity':expectedPreview,'authorization_version':preview['authorization_version'],'proposal_version':preview['proposal_version'],'decision_version':item['version'],'follows_execution_id':preview['follows_execution_id'],'authorization_id':authorizationId,'proposal_id':proposalId,'assignment_sha256':preview['assignment_sha256'],'scope':preview['scope'],'review_at':preview['review_at'],'decision_operation_sha256':item['decision_operation_sha256'],'at':DateTime.now().toUtc().toIso8601String(),'by':caller,'basis':'Existing authenticated exact-plan authorization covers this declared protected-operation dependency; no new approval or operation completion.'};
      d['assignment_authorizations']=[...links,link];d['history']=[...(d['history'] as List? ?? const []),{'at':link['at'],'event':'assignment authorization linked','link':link}];changed=true;
    }
    if(changed)_save(project,all);
    return {'project':project,'proposal_id':proposalId,'authorization_id':authorizationId,'audit_id':auditId,'unchanged':!changed,'linked_decisions':[for(final d in (preview['decisions'] as List).cast<Map>())d['id']]};
  }));

  Map<String, Object?> _evaluate(Map<String, Object?> stored) {
    final d = Map<String, Object?>.of(stored);
    final state = d['state'];
    if (state == 'cancelled' ||
        state == 'superseded' ||
        state == 'declined_by_owner' ||
        state == 'closed_by_owner' ||
        state == 'covered_by_standing_authorization') {
      return d..['unresolved'] = null;
    }
    if (state == 'decided_by_user') {
      return d
        ..['state'] = 'completed'
        ..['unresolved'] = null;
    }
    if (d['kind'] == 'judgment') {
      return d
        ..['unresolved'] =
            'the user has not recorded this decision (resolve_user_decision with their words)';
    }
    // The owner's explicit authorization of exactly this decision
    // (authorize_assignment, resolve_user_decision or the Approval Center,
    // from an authenticated identity) permits its operation, within the
    // decision's own stated limits; revoking it reopens the decision.
    final grant = authorizations.forDecision('${d['project']}', '${d['id']}');
    if (grant?['state'] == 'granted') {
      return d
        ..['state'] = 'authorized_by_owner'
        ..['unresolved'] = null
        ..['owner_authorization'] = {
          'id': grant!['id'],
          'granted_at': grant['granted_at'],
          'by': grant['by'],
          'origin': grant['origin'],
          'user_request': grant['user_request'],
        };
    }
    final assignmentGrant=_assignmentGrant(d);
    if (assignmentGrant != null) {
      return d
        ..['state'] = 'authorized_by_owner'
        ..['unresolved'] = null
        ..['authorization_scope'] = 'exact_assignment'
        ..['owner_authorization'] = {
          'id': assignmentGrant['id'],
          'assignment_binding': assignmentGrant['assignment_binding'],
          'note': 'Authorized only within the exact assignment; not completed.',
        };
    }
    // The stored state mirrors an owner authorization (see
    // [_mirrorAuthorized]); once nothing authorizes it any more (revoked),
    // the decision is open again.
    if (d['state'] == 'authorized_by_owner') d['state'] = 'pending';
    return d
      ..['unresolved'] = grant?['state'] == 'revoked'
          ? 'the owner revoked authorization ${grant!['id']}'
          : 'no owner authorization covers it yet: the owner\'s explicit '
                'approval of it (resolve_user_decision or '
                'authorize_assignment with decision_id and their words)';
  }

  // ------------------------------------------------------------- actions

  /// The stored decisions of [projectId], newest first, evaluated, without
  /// syncing executions (cheap enough for the dashboard overview).
  List<Map<String, Object?>> stored(String projectId) => [
    for (final d in _load(projectId).reversed) _evaluate(d),
  ];

  /// The evaluated form of a stored decision record.
  Map<String, Object?> evaluate(Map<String, Object?> stored) =>
      _evaluate(stored);

  /// Applies [change] to the stored record of decision [id] and saves it,
  /// all inside one exclusive section of the project's decision lock: an
  /// owner action checks the version it was offered and records itself
  /// together, so of two simultaneous attempts only one applies. Nothing
  /// is saved when [change] throws. [change] must not evaluate decisions
  /// (that may take the same lock).
  T change<T>(
    String projectId,
    String id,
    T Function(Map<String, Object?> stored) change,
  ) => _locked(projectId, () {
    final all = _load(projectId);
    final d = all.where((x) => x['id'] == id).firstOrNull;
    if (d == null) {
      throw ArgumentError('Unknown decision "$id" for $projectId.');
    }
    final out = change(d);
    _save(projectId, all);
    return out;
  });

  Map<String, Object?> _find(String projectId, String id) {
    final d = _load(projectId).where((d) => d['id'] == id).firstOrNull;
    if (d == null) {
      throw ArgumentError('Unknown decision "$id" for $projectId.');
    }
    return d;
  }

  /// Records the user's own decision on a `judgment` decision. A protected
  /// operation is never resolved by words: it needs an authorized plan and
  /// its verified completion.
  Map<String, Object?> decideByUser(
    String projectId,
    String id, {
    required String userRequest,
    required String by,
    String? decision,
  }) {
    final d = _find(projectId, id);
    if (d['kind'] != 'judgment') {
      throw StateError(
        '$id is a ${d['kind']} decision: it is authorized only by the owner\'s '
        'explicit approval of it from an authenticated connection '
        '(authorizeDecision), or by an owner-authorized plan that names it and '
        'completes; never by an instruction to continue.',
      );
    }
    return _setState(projectId, id, 'decided_by_user', {
      'by': by,
      'user_request': redact(userRequest.trim()),
      'decision': ?decision,
    });
  }

  /// Records the owner's explicit approval of the protected-operation
  /// decision [id], bound to the authenticated [caller]: its exact
  /// operation (target and limitations) is what is permitted, nothing more.
  /// The review and the decision's history stay as recorded; repeating it
  /// changes nothing.
  Map<String, Object?> authorizeDecision(
    String projectId,
    String id, {
    required String userRequest,
    required Map<String, Object?> caller,
    required String by,
    Set<String> operations = const {},
  }) {
    final d = _find(projectId, id);
    if (d['kind'] == 'judgment') {
      throw StateError(
        '$id is a judgment decision: record the owner\'s decision with '
        'resolve_user_decision.',
      );
    }
    final now = _evaluate(d);
    if (!unresolvedDecisionStates.contains(now['state']) &&
        now['state'] != 'authorized_by_owner') {
      throw StateError(
        '$id is ${now['state']}; there is nothing to authorize.',
      );
    }
    final grant = authorizations.grant(
      projectId,
      operations: {
        ...operations,
        for (final b in (d['blocks'] as List?) ?? const []) '$b',
      },
      scope: 'Exactly decision $id: ${d['operation']}',
      userRequest: userRequest,
      caller: caller,
      by: by,
      decisionId: id,
      decisionOperation: '${d['operation']}',
    );
    _mirrorAuthorized(projectId, id, '${grant['id']}');
    log('User decision $id authorized by the owner (${grant['id']}).');
    return {..._evaluate(_find(projectId, id)), 'authorization': grant};
  }

  /// Records on the stored decision that the owner's authorization [grantId] covers it, so a reader of the store
  /// (not only this evaluation) no longer sees it as pending. Only the stored `state` and `state_reason` change:
  /// the authorization record and the decision's history are untouched, and [_evaluate] still derives the live
  /// state from the grant, so revoking it reopens the decision. A decision that is not open is left alone.
  void _mirrorAuthorized(String projectId, String id, String grantId) =>
      _locked(projectId, () {
        final all = _load(projectId);
        final d = all.where((x) => x['id'] == id).firstOrNull;
        if (d == null || d['kind'] == 'judgment') return;
        if (!const {'pending', 'authorized_by_owner'}.contains(d['state'])) {
          return;
        }
        final reason = _authorizedReason(grantId);
        if (d['state'] == 'authorized_by_owner' && d['state_reason'] == reason) {
          return;
        }
        d['state'] = 'authorized_by_owner';
        d['state_reason'] = reason;
        _save(projectId, all);
      });

  static String _authorizedReason(String grantId) =>
      'Authorized by the owner (authorization $grantId). The operation is permitted; it is not recorded as done.';

  /// Migration: brings the stored state of every decision of [projectId] that an owner authorization already covers
  /// (still stored as `pending`) in line with that authorization. Callable at any time and idempotent: a second call
  /// changes nothing. It writes only `state`, `state_reason` and `state_backfilled_at` on a decision; authorization
  /// records, history entries, reviews and every other decision are never touched. [dryRun] reports without writing.
  /// Returns the ids it changed (or would change) and the ids it left alone with the reason.
  Map<String, Object?> backfillAuthorizedState(
    String projectId, {
    bool dryRun = false,
  }) {
    final candidates = <String, String>{};
    final skipped = <Map<String, Object?>>[];
    for (final d in _load(projectId)) {
      if (d['state'] != 'pending') continue;
      if (d['kind'] == 'judgment') continue;
      final grant = authorizations.forDecision(projectId, '${d['id']}');
      if (grant?['state'] == 'granted') {
        candidates['${d['id']}'] = '${grant!['id']}';
        continue;
      }
      final assignment = _assignmentGrant(d);
      if (assignment != null) candidates['${d['id']}'] = '${assignment['id']}';
    }
    if (candidates.isEmpty || dryRun) {
      return {'project': projectId, 'dry_run': dryRun, 'updated': candidates.keys.toList(), 'skipped': skipped};
    }
    final updated = _locked(projectId, () {
      final all = _load(projectId);
      final done = <String>[];
      final at = DateTime.now().toUtc().toIso8601String();
      for (final d in all) {
        final grantId = candidates['${d['id']}'];
        if (grantId == null || d['state'] != 'pending') continue;
        d['state'] = 'authorized_by_owner';
        d['state_reason'] = _authorizedReason(grantId);
        d['state_backfilled_at'] = at;
        done.add('${d['id']}');
      }
      if (done.isNotEmpty) _save(projectId, all);
      return done;
    });
    if (updated.isNotEmpty) {
      log('Backfilled the stored state of ${updated.length} owner-authorized decision(s) of $projectId.');
    }
    return {'project': projectId, 'dry_run': false, 'updated': updated, 'skipped': skipped};
  }

  /// Records that a pending protected-operation decision only asks for a
  /// routine development operation the owner authorized permanently
  /// ([routineOperations]): it stops blocking, its history says why, and
  /// the review that raised it stays as recorded. Refused unless the
  /// operation positively matches [category] and mentions nothing
  /// consequential; judgment decisions are never covered.
  Map<String, Object?> applyStandingAuthorization(
    String projectId,
    String id, {
    required String category,
    required String reason,
    required String by,
  }) {
    final d = _find(projectId, id);
    final routine = routineOperations[category];
    if (routine == null) {
      throw ArgumentError(
        'Unknown category "$category"; one of '
        '${routineOperations.keys.join(', ')}.',
      );
    }
    if (d['kind'] != 'protected_operation') {
      throw StateError(
        '$id is a ${d['kind']} decision: only the owner decides it.',
      );
    }
    final op = '${d['operation'] ?? ''}';
    final bad = consequentialOperation.firstMatch(op);
    if (bad != null) {
      throw StateError(
        '$id mentions "${bad[0]}", a consequential operation: it needs the '
        'owner (an authorized plan or their decision).',
      );
    }
    if (!routine.identifies.hasMatch(op)) {
      throw StateError(
        '$id does not positively identify ${routine.label}; it stays '
        'pending for the owner.',
      );
    }
    return _setState(projectId, id, 'covered_by_standing_authorization', {
      'by': by,
      'category': category,
      'basis':
          'the owner\'s standing authorization of routine development '
          'operations (${routine.label})',
      'reason': redact(reason.trim()),
    });
  }

  /// Withdraws a decision the user no longer needs (their own action).
  Map<String, Object?> cancel(
    String projectId,
    String id, {
    required String by,
    String? reason,
  }) => _setState(projectId, id, 'cancelled', {'by': by, 'reason': ?reason});

  Map<String, Object?> _setState(
    String projectId,
    String id,
    String state,
    Map<String, Object?> basis,
  ) => _locked(projectId, () {
    final all = _load(projectId);
    final d = all.firstWhere((x) => x['id'] == id);
    if (!['pending', 'authorized', 'authorized_by_owner', 'failed'].contains(d['state']) &&
        d['state'] != state) {
      throw StateError('$id is ${d['state']}; it cannot become $state.');
    }
    d['state'] = state;
    (d['history'] as List).add({
      'at': DateTime.now().toUtc().toIso8601String(),
      'state': state,
      ...basis,
    });
    _save(projectId, all);
    log('User decision $id: $state by ${basis['by']}.');
    return _evaluate(d);
  });

}
