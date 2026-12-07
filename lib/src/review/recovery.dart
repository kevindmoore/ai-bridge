import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';

/// Unresolved-problem categories that are ordinary engineering failures: a
/// corrective cycle can address them.
const _engineering = {
  'test_failure',
  'analyzer_error',
  'build_failure',
  'shell_command_failure',
  'application_exception',
  'tool_error',
  'timeout',
  'subagent_error',
  'claude_error',
  'claude_stderr',
};

/// How [e] ended and whether an ordinary corrective cycle can continue it
/// (stored in the completion record as `recovery`). Recoverable: a time
/// limit reached, failing tests, analyzer findings, application errors, an
/// interrupted or failed Claude Code process. Not recoverable without the
/// user: their own Stop, an authentication problem, or evidence that was
/// never finalized (nothing reliable to review). A protected denial is
/// recoverable only with that operation excluded.
Map<String, Object?> classifyRecovery(
  Execution e,
  Map<String, Object?> record,
) {
  final verification = (record['verification'] as Map?) ?? const {};
  final items = ((record['unresolved_items'] as List?) ?? const []).cast<Map>();
  final categories = {for (final x in items) '${x['category']}'}.toList()
    ..sort();
  final checksFailed = (verification['checks_failed'] as int?) ?? 0;
  final denials = (record['denials_needing_user'] as int?) ?? 0;
  final checkpoints = readCheckpoints(e.dir);
  final needsUser = <String>[];
  String classification;
  if (e.state == ExecutionState.cancelled) {
    classification = 'cancelled_by_user';
    needsUser.add('the user cancelled it');
  } else if (verification['subscription_verified'] == false ||
      categories.contains('authentication_failure')) {
    classification = 'authentication';
    needsUser.add('Claude Code authentication must be fixed by the user');
  } else if (verification['evidence_finalized'] != true) {
    classification = 'missing_evidence';
    needsUser.add('the evidence was not finalized, so it cannot be reviewed');
  } else if (e.timedOut) {
    classification = 'timeout';
  } else if (e.interrupted) {
    classification = 'interrupted';
  } else if (e.state == ExecutionState.failed) {
    classification = 'process_failure';
  } else if (checksFailed > 0 || categories.contains('test_failure')) {
    classification = 'test_failure';
  } else if (categories.contains('analyzer_error')) {
    classification = 'analyzer';
  } else if (categories.any(_engineering.contains)) {
    classification = 'application_error';
  } else {
    classification = 'clean';
  }
  return {
    'classification': classification,
    'recoverable': needsUser.isEmpty,
    'needs_user': needsUser,
    'categories': categories,
    'protected_denials': denials,
    if (denials > 0)
      'exclusion':
          'a protected operation was denied: a corrective cycle must '
          'exclude it (protected_operations_excluded=true) and never retry it',
    'partial_work': {
      'changed_files': record['changed_files'],
      'checks_passed': verification['checks_passed'],
      'checks_failed': checksFailed,
      'checkpoints': checkpoints.length,
      'last_checkpoint': checkpoints.lastOrNull,
    },
  };
}

/// One line for ChatGPT and the corrective prompt.
String describeRecovery(Map<String, Object?> r) {
  final p = (r['partial_work'] as Map?) ?? const {};
  final last = p['last_checkpoint'] as Map?;
  return '${r['classification']}'
      '${r['recoverable'] == true ? ' (recoverable)' : ' (needs the user: ${(r['needs_user'] as List).join('; ')})'}'
      '; partial work: ${p['changed_files'] ?? 'unknown'} changed file(s), '
      '${p['checks_passed'] ?? 0} check(s) passed, ${p['checks_failed'] ?? 0} '
      'failed'
      '${last == null ? '' : '; last checkpoint at ${last['minute']} min (${last['files_edited_count']} file(s) edited, ${last['test_commands']} test command(s))'}'
      '${r['exclusion'] == null ? '' : '; ${r['exclusion']}'}';
}

/// The progress checkpoints recorded for an execution (oldest first).
List<Map<String, Object?>> readCheckpoints(String dir) {
  final f = File('$dir/checkpoints.jsonl');
  if (!f.existsSync()) return const [];
  return [
    for (final l in f.readAsLinesSync())
      if (l.trim().isNotEmpty) (jsonDecode(l) as Map).cast<String, Object?>(),
  ];
}
