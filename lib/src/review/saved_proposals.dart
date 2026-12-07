import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../execution/execution.dart';
import 'canonical.dart';

/// Exact `propose_next_assignment` arguments saved for a project, so the reviewer can recover them from the project
/// handoff instead of a file it may not read.
///
/// The store is the Bridge's own (`<state>/saved_proposals/<project>.json`); no caller names a path, and a project's
/// workspace cannot plant one. A saved draft is bound to its project, to the predecessor execution it follows and to
/// that predecessor's exact review time. [view] re-checks every binding on each read and returns the arguments only while
/// all hold; a stale, cross-project, already published or invalid draft is reported without them. A draft is never a
/// proposal: it publishes, approves and launches nothing, and every Monitor approval gate applies unchanged once the
/// reviewer publishes it.
class SavedProposals {
  SavedProposals(this.stateDir);
  final String stateDir;

  /// The top-level arguments `propose_next_assignment` accepts (with `project` and the assignment scope fields);
  /// `test/saved_proposal_test.dart` keeps this equal to the tool's schema.
  static const argumentNames = {
    'project', 'assignment', 'objective', 'milestone_number', 'milestone_name', 'acceptance_criteria',
    'starts_automatically', 'queue_id', 'follows_execution_id', 'continuation_kind', 'correction_reason',
    'tests_to_rerun', 'hypothesis_id',
    'protected_operations_excluded', 'release_owner_authorization_id', 'agent', 'model', 'effort',
    ...scopeNames,
  };

  /// The assignment scope fields (`assignmentScopeProperties`), parsed by `AssignmentScope.fromJson`.
  static const scopeNames = {
    'protected_operations', 'owner_authorization_id', 'protected_target', 'depends_on_decisions',
    'independent_of_decisions',
  };
  static const required = ['project', 'assignment', 'objective', 'acceptance_criteria', 'follows_execution_id'];

  String _path(String projectId) => '$stateDir/saved_proposals/$projectId.json';

  Map<String, Object?>? read(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return null;
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } on Object {
      return {'unreadable': true};
    }
  }

  /// Why [arguments] cannot be saved or published for [project] as they stand, or null.
  static String? argumentProblem(ProjectConfig project, Map arguments, {Set<String>? allowed}) {
    final unknown = arguments.keys.map((k) => '$k').where((k) => !(allowed ?? argumentNames).contains(k)).toList()..sort();
    if (unknown.isNotEmpty) return 'propose_next_assignment does not accept ${unknown.join(', ')}';
    final missing = required.where((k) => arguments[k] is! String || (arguments[k] as String).trim().isEmpty).toList();
    if (missing.isNotEmpty) return 'the saved arguments lack ${missing.join(', ')}';
    if (arguments['project'] != project.id) {
      return 'the saved arguments name project "${arguments['project']}", not ${project.id}';
    }
    return null;
  }

  /// Saves the exact [arguments] for [project], bound to the predecessor they follow and its review time. Replaces an
  /// earlier draft of the same project. Throws [StateError] naming the problem; writes nothing then.
  Map<String, Object?> save(
    ProjectConfig project,
    Map<String, Object?> arguments, {
    required Execution? predecessor,
    required Map? predecessorReview,
    String savedBy = 'local operator (bridge_server saved-proposal save)',
    Set<String>? allowed,
  }) {
    final problem = argumentProblem(project, arguments, allowed: allowed);
    if (problem != null) throw StateError(problem);
    final follows = arguments['follows_execution_id'] as String;
    if (predecessor == null || predecessor.id != follows || predecessor.projectId != project.id) {
      throw StateError('$follows is not an execution of ${project.id}');
    }
    final status = predecessorReview?['status'];
    if ((status != 'reviewed' && status != 'needs_correction') || predecessorReview?['at'] is! String) {
      throw StateError('$follows has no recorded review; a proposal follows a reviewed execution');
    }
    final record = <String, Object?>{
      'schema_version': 1,
      'project': project.id,
      'follows_execution_id': follows,
      'predecessor_review_at': predecessorReview!['at'],
      'arguments': arguments,
      'arguments_sha256': canonicalSha256(arguments),
      'saved_at': DateTime.now().toUtc().toIso8601String(),
      'saved_by': savedBy,
    };
    final f = File(_path(project.id))..parent.createSync(recursive: true);
    final tmp = File('${f.path}.tmp');
    tmp.writeAsStringSync('${const JsonEncoder.withIndent(' ').convert(record)}\n', flush: true);
    tmp.renameSync(f.path);
    return record;
  }

  bool clear(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return false;
    f.deleteSync();
    return true;
  }

  /// The handoff's view of [project]'s saved draft (null when none is saved). `state` is `ready` (with the exact
  /// `arguments`), `published`, `stale` or `invalid` (each with `reason` and without the arguments).
  ///
  /// [head] is the project's current predecessor (the continuation's), [review] that execution's current review,
  /// [active] whether an execution is running or queued, and [planned] the proposal already published, if any.
  Map<String, Object?>? view(
    ProjectConfig project, {
    required Execution? head,
    required Map? review,
    required bool active,
    required Map? planned,
    Set<String>? allowed,
  }) {
    final saved = read(project.id);
    if (saved == null) return null;
    Map<String, Object?> refuse(String state, String reason) => {
      'state': state,
      'reason': reason,
      'follows_execution_id': saved['follows_execution_id'],
      'arguments_sha256': saved['arguments_sha256'],
      'saved_at': saved['saved_at'],
      'note': 'The saved arguments are withheld; nothing was published or approved.',
    };
    final arguments = saved['arguments'];
    if (saved['schema_version'] != 1 || arguments is! Map || saved['arguments_sha256'] != canonicalSha256(arguments)) {
      return refuse('invalid', 'the saved draft is unreadable or its arguments do not match their recorded hash');
    }
    if (saved['project'] != project.id || arguments['project'] != project.id) {
      return refuse('invalid', 'the saved draft belongs to project "${saved['project']}" / "${arguments['project']}", not ${project.id}');
    }
    final follows = saved['follows_execution_id'];
    if (arguments['follows_execution_id'] != follows) {
      return refuse('invalid', 'the saved arguments follow a different execution than the draft is bound to');
    }
    if (head == null || head.id != follows) {
      return refuse('stale', 'the project moved on: its current predecessor is ${head?.id ?? 'none'}, not $follows');
    }
    if (review?['at'] != saved['predecessor_review_at']) {
      return refuse('stale', 'the review of $follows changed (${review?['at'] ?? 'none'}, saved against ${saved['predecessor_review_at']})');
    }
    final assignment = arguments['assignment'];
    if (planned != null && planned['follows_execution_id'] == follows && planned['status'] != 'cancelled') {
      final same = planned['assignment'] == assignment;
      return {
        ...refuse(same ? 'published' : 'stale', same
            ? 'this exact assignment is already published as ${planned['proposal_id']}'
            : 'a different proposal (${planned['proposal_id']}) is already published for $follows'),
        'proposal_id': planned['proposal_id'],
      };
    }
    if (active) return refuse('stale', 'an execution of ${project.id} is active; a proposal follows finished work');
    final problem = argumentProblem(project, arguments, allowed: allowed);
    if (problem != null) return refuse('invalid', problem);
    return {
      'state': 'ready',
      'follows_execution_id': follows,
      'predecessor_review_at': saved['predecessor_review_at'],
      'arguments_sha256': saved['arguments_sha256'],
      'saved_at': saved['saved_at'],
      'saved_by': saved['saved_by'],
      'arguments': arguments,
      'instruction':
          'A proposal is saved for $follows. To publish it, show the user the complete assignment, objective and '
          'acceptance criteria, then call propose_next_assignment with exactly these arguments. Publishing records a '
          'pending proposal; it is not an approval. Any owner approval of the assignment is given by the owner in the Monitor.',
    };
  }
}
