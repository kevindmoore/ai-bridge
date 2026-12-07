import 'evidence_explanations.dart' show failingFilesUnknown, laterPassingChecksOfSameKind, openFailedCheck;
import 'review_errors.dart';

/// Every recorded problem that currently blocks a disposition, with the evidence it comes from, its classification, why
/// it blocks, the artifact involved and the supported operation that resolves it. A blocker is never summarized away: a
/// review that cannot be closed always says exactly which records stand in the way.
List<Map<String, Object?>> evidenceBlockers(List<Map<String, Object?>> checks, ErrorReport errors) {
  String clip(Object? s, [int n = 140]) => '$s'.length > n ? '${'$s'.substring(0, n)}…' : '$s';
  // The first later passing check of the same kind in this run, for a failed check the owner may mark as covered by it
  // (Monitor: "Mark as covered by the later passing check"). Null when there is none: only a fix can clear it then.
  // Only a later pass that analyzed the failing files is offered when those files are known (2026-11-25).
  Map<String, Object?>? laterPassingCheck(String id, Object? step) {
    final failed = openFailedCheck(checks, id, step as String?);
    return failed == null ? null : laterPassingChecksOfSameKind(checks, failed, sameFiles: true).firstOrNull;
  }

  String? laterPassing(String id, Object? step) {
    final by = laterPassingCheck(id, step);
    return by == null ? null : 'ev_${by['seq']}${by['step'] == null ? '' : '/${by['step']}'}';
  }

  // What the owner compares before clearing: the later check's own command, and whether the Bridge confirmed the files.
  Map<String, Object?>? laterPassingFacts(String id, Object? step) {
    final by = laterPassingCheck(id, step);
    if (by == null) return null;
    final failed = openFailedCheck(checks, id, step as String?)!;
    return {
      'later_passing_command': clip(by['command'], 200),
      'failed_command': clip(failed['command'], 200),
      'same_files': failingFilesUnknown(failed) ? 'not_confirmed' : 'confirmed',
    };
  }

  final out = <Map<String, Object?>>[];
  final seen = <String>{};
  for (final x in errors.items) {
    if (x.classification != 'active_unresolved' && x.classification != 'unverified') continue;
    final derived = x.key.startsWith('retained:');
    final step = x.evidence['step'];
    final id = x.eventId ?? 'unattributed';
    final failed = x.classification == 'active_unresolved';
    final resolve = derived
        ? failed
              ? 'Fix the defect and re-run the validator, or, if the identical failure existed before this execution and this execution changed none of the files it names, record explain_evidence kind baseline_unchanged with baseline.path set to that earlier retained output. A failure of a project check is never explained away without such a baseline.'
              : x.evidence['output_unavailable'] == true
              ? 'This invocation\'s output is permanently lost; it is never reconstructed. It stops blocking only if a LATER invocation of the identical command wrote the same retained file and the Bridge verified that later outcome: a later pass resolves it automatically; a later failure resolves it only with an audited explain_evidence kind baseline_unchanged on that later invocation. Otherwise re-run the validator writing each invocation to its own file.'
              : 'Re-run the validator redirecting its complete output to a file under the project and echoing its exit status, then call reconcile_execution_evidence.'
        : failed
        ? 'Fix the defect and re-run the check so a later verified run covers it; a verified failure cannot be explained away. Only a deliberate pre-fix probe test that was removed and whose every case is paired with a regression test that a later verified run passed can be recorded, with explain_evidence kind superseded_probe.'
        : (x.category == 'application_exception' || x.category == 'shell_command_failure' || x.category == 'tool_error')
        ? '${RegExp(r'parse error|defining function based on alias').hasMatch('${x.evidence['detail'] ?? ''}') ? 'If the shell refused to parse this command (nothing ran) and a LATER successful command wrote the same report from the same inputs, record explain_evidence kind superseded_artifact_command with target.event_id this evidence, replacement.event_id the later command and artifact.path the report; preview shows exactly which fact is missing. ' : ''}If this was a read-only inline inspection (or a read-only jq filter) that crashed in its own script, record explain_evidence kind exploratory_superseded citing later Bridge-verified passing checks (supporting_event_ids) and a retained artifact that consumed the same inputs (supporting_artifacts). Otherwise re-run the identical command successfully.'
        : 'Re-run the operation so a later verified run supersedes it; no explanation operation covers this error shape.';
    if (seen.add('$id|$step|${x.key}')) {
      out.add({
        'evidence_id': id,
        'step': ?step,
        'source': derived ? 'retained_validator_output' : 'error_report',
        'category': x.category,
        'classification': x.classification,
        'reason': x.evidence['basis'] ?? clip(x.evidence['detail'] ?? x.title),
        'artifact': x.evidence['retained_file'],
        'check': clip(x.evidence['target'] ?? x.title),
        'resolve_with': resolve,
        if (failed) 'later_passing_check': ?laterPassing(id, step),
        if (failed) ...?laterPassingFacts(id, step),
      });
    }
  }
  for (final c in checks) {
    if (c['derived_from'] != null || c['resolution'] != null) continue;
    // A configured name list that matches the failing names is only an unverified claim: names alone never make a failure
    // inherited, so it stays a blocker. Only an audited explanation (a `resolution`, skipped above) binds it to retained baseline
    // evidence.
    final status = c['status'];
    if (status != 'unknown' && status != 'failed' && status != 'command_error') continue;
    final id = 'ev_${c['seq']}';
    if (out.any((b) => b['evidence_id'] == id && b['step'] == null && b['classification'] != 'unknown')) continue;
    if (!seen.add('$id|${c['kind']}|check')) continue;
    final wrong = c['wrong_command'] as Map?;
    out.add({
      'evidence_id': id,
      'source': 'check',
      'category': wrong == null ? '${c['kind']}' : 'wrong_command',
      // The wrong tool for the project ran no test: not a failed check of the work (2026-11-24).
      'classification': status == 'unknown' ? 'unknown' : wrong != null ? 'unverified' : 'active_unresolved',
      'reason': c['basis'] ?? 'No trustworthy verdict was established.',
      'artifact': null,
      'check': clip(c['command']),
      if (status != 'unknown' && wrong == null) 'later_passing_check': ?laterPassing(id, null),
      'resolve_with': wrong != null
          ? 'Wrong command for this project; nothing was tested. Run the working equivalent instead: ${wrong['equivalent']}'
          : status == 'unknown'
          ? 'Re-run the command in plain form, or redirect each validator\'s complete output to a retained file and echo its exit status, then call reconcile_execution_evidence.'
          : 'Fix the defect and re-run the check so a later verified run covers it. A removed deliberate pre-fix probe whose cases are all paired with later-passing regression tests can be recorded with explain_evidence kind superseded_probe.',
    });
  }
  return out;
}
