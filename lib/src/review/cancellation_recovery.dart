import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../execution/manager.dart';
import '../log.dart';
import '../security/redact.dart';
import '../state_lock.dart';

/// The owner's explicit authorization to continue after an execution they
/// cancelled. A cancellation is a permanent historical fact: the execution
/// stays `cancelled`, and its completion record (classification
/// `cancelled_by_user`) and its review are never rewritten. This separate
/// record is the owner's later decision that development may go on from
/// that execution.
///
/// Each authorization is narrow: one cancelled execution, one successor.
/// It lifts only the cancellation. Every other gate still applies: the
/// independent review, a user decision that review required, protected
/// operations, pause and stop, and one successor per predecessor.
///
/// Only the authorization itself is stored. Whether it has been used or
/// superseded is derived from the executions on every read, so a restart or
/// a repeated request reports the same thing.
class CancellationRecovery {
  CancellationRecovery(this.manager);

  final ExecutionManager manager;

  String _path(String projectId) =>
      '${manager.config.stateDir}/recovery/$projectId.json';

  List<Map<String, Object?>> _load(String projectId) {
    final f = File(_path(projectId));
    if (!f.existsSync()) return [];
    return [
      for (final r
          in (jsonDecode(f.readAsStringSync()) as Map)['authorizations']
              as List)
        (r as Map).cast<String, Object?>(),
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

  /// The recorded authorization for [e], evaluated, or null.
  Map<String, Object?>? forExecution(Execution e) {
    final stored = _load(
      e.projectId,
    ).where((r) => r['execution_id'] == e.id).firstOrNull;
    return stored == null ? null : _evaluate(stored, e);
  }

  /// Whether the owner authorized recovery after [e] and it is unused.
  bool authorizes(Execution e) => forExecution(e)?['state'] == 'authorized';

  Map<String, Object?> _evaluate(Map<String, Object?> stored, Execution e) {
    final successor = _successorOf(e);
    final latest = _latestFinished(e.projectId);
    return {
      ...stored,
      'state': successor != null
          ? 'used'
          : latest?.id == e.id
          ? 'authorized'
          : 'superseded',
      'successor': successor?.id,
    };
  }

  Execution? _successorOf(Execution e) => manager
      .recent(e.projectId, limit: 50)
      .where((x) => x.followsExecutionId == e.id)
      .firstOrNull;

  Execution? _latestFinished(String projectId) => manager
      .recent(projectId, limit: 50)
      .where((x) => !isActive(x.state))
      .firstOrNull;

  /// Records the owner's authorization to recover [executionId], quoting
  /// their words. Idempotent: a repeated request returns the existing
  /// authorization unchanged (`unchanged: true`). Refused (StateError) for
  /// an execution that was not cancelled, is not the project's latest
  /// finished execution, or was already continued without one.
  Map<String, Object?> authorize(
    String projectId,
    String executionId, {
    required String userRequest,
    required String by,
  }) => StateLock.run(
    '${manager.config.stateDir}/recovery/$projectId.lock',
    () {
      final e = manager.get(executionId);
      if (e == null || e.projectId != projectId) {
        throw ArgumentError('$executionId is not an execution of $projectId.');
      }
      final all = _load(projectId);
      final existing = all.where((r) => r['execution_id'] == e.id).firstOrNull;
      if (existing != null) {
        return {..._evaluate(existing, e), 'unchanged': true};
      }
      if (e.state != ExecutionState.cancelled) {
        throw StateError(
          '$executionId was not cancelled (it is ${e.lifecycle}); there is no '
          'cancellation to recover from.',
        );
      }
      final successor = _successorOf(e);
      if (successor != null) {
        throw StateError(
          '$executionId was already continued by ${successor.id}; nothing to '
          'authorize.',
        );
      }
      final latest = _latestFinished(projectId);
      if (latest?.id != e.id) {
        throw StateError(
          '$executionId is not the latest finished execution of $projectId '
          '(${latest?.id ?? 'none'} is): development continues only from the '
          'latest one.',
        );
      }
      final record = {
        'id': 'rec-${e.id}',
        'project': projectId,
        'execution_id': e.id,
        'authorized_at': DateTime.now().toUtc().toIso8601String(),
        'by': by,
        'user_request': _clip(redact(userRequest.trim()), 500),
        'scope':
            'One successor of ${e.id}. It lifts only the cancellation: the '
            'independent review, user decisions, protected operations, pause '
            'and stop still apply, and the successor must stay within the '
            'cancelled assignment\'s limits.',
      };
      all.add(record);
      _save(projectId, all);
      log('Recovery after cancelled ${e.id} authorized by $by.');
      return {..._evaluate(record, e), 'unchanged': false};
    },
  );
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
