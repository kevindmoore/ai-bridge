import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'corrected_check.dart' show ScriptDiagnostic;

/// Evidence follow-ups: verification-only assignments linked to a finished execution whose review left evidence items
/// open. An authorized caller selects the items; the Bridge writes the assignment (re-run each item's command in plain
/// form, change nothing) and records the plan on the original (`evidence_followups.json`), then launches it through the
/// ordinary `run_claude_task` gates as the next run of the original's verification chain. A later follow-up may cover
/// what an earlier attempt left open. Each attempt is kept; the original's raw history, review, acceptance verdict and
/// approvals are never changed. Reconciliation (`reconcile_execution_evidence`) reads the finished runs; it never
/// launches anything, and the plan itself proves nothing: only Bridge-verified re-runs close an item.
String _file(Execution e) => '${e.dir}/evidence_followups.json';

List<Map<String, Object?>> readEvidenceFollowups(Execution e) {
  final f = File(_file(e));
  if (!f.existsSync()) return const [];
  try {
    return [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
  } catch (_) {
    return const [];
  }
}

List<Map<String, Object?>> _readStrict(Execution e) {
  final f = File(_file(e));
  if (!f.existsSync()) return [];
  try {
    return [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
  } catch (_) {
    throw StateError('The recorded evidence follow-ups of ${e.id} are unreadable; nothing was changed so they are not overwritten.');
  }
}

/// Appends [plan] unless one with its id is recorded (the stored one is returned, unchanged). Atomic across callers.
({Map<String, Object?> plan, bool added}) appendEvidenceFollowupOnce(Execution e, Map<String, Object?> plan) =>
    StateLock.run('${_file(e)}.lock', () {
      final all = _readStrict(e);
      final prior = all.where((x) => x['id'] == plan['id']).firstOrNull;
      if (prior != null) return (plan: prior, added: false);
      writeAtomic(_file(e), const JsonEncoder.withIndent('  ').convert([...all, plan]));
      return (plan: plan, added: true);
    });

/// Appends one launch attempt (`{at, outcome, execution_id?, reason?, caller}`) to the plan [id]: the audit of every
/// launch and refusal. The plan's identity (items, assignment) never changes.
void recordFollowupLaunch(Execution e, String id, Map<String, Object?> attempt) => StateLock.run('${_file(e)}.lock', () {
  final all = _readStrict(e);
  final i = all.indexWhere((x) => x['id'] == id);
  if (i < 0) throw StateError('Evidence follow-up $id is not recorded on ${e.id}.');
  all[i] = {
    ...all[i],
    'launches': [...(all[i]['launches'] as List? ?? const []), attempt],
  };
  writeAtomic(_file(e), const JsonEncoder.withIndent('  ').convert(all));
});

/// The verification-only assignment for [items] of [original] (each with the exact commands to re-run, in order).
String followupAssignment({
  required Execution original,
  required String followupId,
  required int attempt,
  required String root,
  required List<({String item, String command, List<String> rerun, ScriptDiagnostic? correct})> items,
}) {
  final b = StringBuffer()
    ..writeln('Evidence-only verification (follow-up $followupId, attempt $attempt) for ${original.id}.')
    ..writeln()
    ..writeln('Re-run only the commands below, from the project root $root, so the Bridge can verify each open evidence item of ${original.id}. '
        'This is not a new experiment and not a correction: do not edit, create, move or delete any file, do not change the '
        "experiment's fixtures, results or implementation, and do not re-run the experiment itself.")
    ..writeln()
    ..writeln('Rules for every command:')
    ..writeln('- Run each command exactly as written, as its own Bash call, with nothing added: no pipes, no `| tail`/`| head`, '
        'no `||`, no `2>/dev/null`, no `; echo \$?`, no `cd` into another directory and no wrapper script.')
    ..writeln('- If a command fails, report its exit code and output as they are. Do not repair it, retry it in a different form, or '
        'substitute another command.')
    ..writeln('- Report each item with the exact command, its exit code and the end of its output.')
    ..writeln();
  for (final x in items) {
    if (x.correct case final d?) {
      // A diagnostic whose inline script crashed in its own code: re-running it would crash again.
      b
        ..writeln('${x.item} (original command: ${_oneLine(x.command)}):')
        ..writeln('  Its inline ${d.interpreter} script crashed in its own code. Correct only that script\'s own error, without changing '
            'which files it reads or what it computes, and run the corrected script alone as ONE Bash call of exactly this form, '
            'with nothing before or after it in that call:')
        ..writeln("  ${d.interpreter} - <<'EOF'")
        ..writeln('  <the corrected script>')
        ..writeln('  EOF')
        ..writeln('  It must read exactly ${d.inputs.join(', ')} (named by the same paths) and only read. Do not re-run the shell commands that '
            'preceded it. The original script, for reference:')
        ..writeln(d.body.trimRight())
        ..writeln();
      continue;
    }
    b.writeln('${x.item} (original command: ${_oneLine(x.command)}):');
    for (final (i, c) in x.rerun.indexed) {
      b.writeln('  ${i + 1}. ${c.contains('\n') ? '\n$c\n' : c}');
    }
    b.writeln();
  }
  b.writeln('Finish with a short table: item, command, exit code, result. Change no files.');
  return b.toString().trim();
}

String _oneLine(String s) {
  final one = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return one.length > 200 ? '${one.substring(0, 200)}…' : one;
}
