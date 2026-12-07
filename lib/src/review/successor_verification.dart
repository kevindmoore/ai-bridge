import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../execution/execution.dart';
import '../execution/manager.dart';
import '../monitor/monitor_classify.dart' show validationKind;
import '../security/paths.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'evidence_explanations.dart' show changedPaths, executionCommands;
import 'corrected_check.dart';
import 'evidence_followup.dart' show readEvidenceFollowups;
import 'lineage.dart' show isFinishedWork, occupyingSuccessor;
import 'review_errors.dart' show ErrorItem, ErrorReport;
import 'review_events.dart';

/// Evidence for a finished execution supplied by its explicitly linked verification successor.
///
/// A verification successor is launched from the original's recorded review to re-run the checks that review could not
/// accept. Its passing checks may then close the original's open items, one binding per item:
///
/// * the successor directly follows the original (`follows_execution_id` and the continuation's `predecessor`), was
///   launched from the original's current review, ran, finished and had its evidence finalized;
/// * every replacement is a check the Bridge itself verified as passed in the successor (or a plain, unwrapped command
///   that the Bridge observed succeed), never a wrapped pipeline or compound command whose status is unknown;
/// * the replacements are the original command exactly, or exactly its plain-form segments, each segment covered once;
/// * the successor changed none of the inputs the original command names, and every retained output a replacement relies
///   on still exists with the bound content.
///
/// A binding is an audited record on the original (`successor_verifications.json`), re-verified every time evidence is
/// classified, exactly like an explanation: a changed or missing artifact makes it lapse and the item blocks again. The
/// original's raw history, review, acceptance verdict and approvals are never changed; the original's check keeps its
/// status and gains a `resolution` that names the successor's check.
String _file(Execution e) => '${e.dir}/successor_verifications.json';

List<Map<String, Object?>> readSuccessorVerifications(Execution e) {
  final f = File(_file(e));
  if (!f.existsSync()) return const [];
  try {
    return [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
  } catch (_) {
    return const [];
  }
}

/// Appends [record] unless one with its id is already recorded (then the stored one is returned, unchanged). Atomic
/// across callers; an unreadable file is reported, never replaced.
({Map<String, Object?> record, bool added}) appendSuccessorVerificationOnce(Execution e, Map<String, Object?> record) =>
    StateLock.run('${_file(e)}.lock', () {
      final f = File(_file(e));
      var all = <Map<String, Object?>>[];
      if (f.existsSync()) {
        try {
          all = [for (final x in (jsonDecode(f.readAsStringSync()) as List).whereType<Map>()) Map<String, Object?>.from(x)];
        } catch (_) {
          throw StateError('The recorded successor verifications of ${e.id} are unreadable; nothing was added so they are not overwritten.');
        }
      }
      final prior = all.where((x) => x['id'] == record['id']).firstOrNull;
      if (prior != null) return (record: prior, added: false);
      writeAtomic(f.path, const JsonEncoder.withIndent('  ').convert([...all, record]));
      return (record: record, added: true);
    });

/// Removes the record [id] (an audited write that was refused after the append).
void removeSuccessorVerification(Execution e, String id) => StateLock.run('${_file(e)}.lock', () {
  final all = readSuccessorVerifications(e);
  final kept = all.where((x) => x['id'] != id).toList();
  if (kept.length == all.length) return;
  final f = File(_file(e));
  if (kept.isEmpty) {
    f.deleteSync();
  } else {
    writeAtomic(f.path, const JsonEncoder.withIndent('  ').convert(kept));
  }
});

/// The evidence follow-up plan [s] was launched for, when its continuation names [original] (see evidence_followup.dart).
Map<String, Object?>? followupLinkOf(Execution original, Execution s) {
  final f = s.continuation?['evidence_followup'];
  return f is Map && f['original_execution_id'] == original.id ? f.cast<String, Object?>() : null;
}

/// Why [s] is not a verification run of [original] reviewed at [reviewAt] by its link alone (its own state is not
/// judged), or null. A verification run is either the original's direct, explicitly linked verification successor, or
/// a recorded evidence follow-up of the original whose every predecessor back to the original is itself one: a chain
/// of verification-only runs in the original's own project.
String? _verificationLinkProblem(ExecutionManager manager, Execution original, Execution s, Object? reviewAt, Set<String> seen) {
  if (s.projectId != original.projectId) {
    return '${s.id} belongs to project ${s.projectId}, not ${original.projectId}; evidence never crosses projects.';
  }
  if (!seen.add(s.id)) return '${s.id} is part of a follows cycle.';
  final followup = followupLinkOf(original, s);
  if (followup == null) {
    if (s.followsExecutionId != original.id || s.continuation?['predecessor'] != original.id) {
      return '${s.id} is not a successor of ${original.id}: it must follow it directly and name it as its predecessor.';
    }
    final launchedFrom = (s.continuation?['predecessor_review'] as Map?)?['at'] ?? (s.continuation?['proposal'] as Map?)?['review_at'];
    if (reviewAt == null || launchedFrom != reviewAt) {
      return '${s.id} was not launched from the current review of ${original.id} (launched from ${launchedFrom ?? 'no review'}, current $reviewAt).';
    }
    return null;
  }
  if (reviewAt == null || followup['review_at'] != reviewAt) {
    return '${s.id} was planned against review ${followup['review_at'] ?? 'none'} of ${original.id}, not its current review $reviewAt.';
  }
  final plan = readEvidenceFollowups(original).where((p) => p['id'] == followup['id']).firstOrNull;
  if (plan == null || jsonEncode(plan['items']) != jsonEncode(followup['items'])) {
    return '${s.id} names evidence follow-up ${followup['id']}, which is not recorded on ${original.id} with those items.';
  }
  final prev = s.followsExecutionId == null ? null : manager.get(s.followsExecutionId!);
  if (prev == null) return '${s.id} follows no execution, so it cannot be bound to ${original.id}.';
  if (prev.id == original.id) return null;
  final upstream = _verificationLinkProblem(manager, original, prev, reviewAt, seen);
  if (upstream != null) return '${s.id} follows ${prev.id}, which is not a verification run of ${original.id}: $upstream';
  if (isActive(prev.state) || !isFinishedWork(prev)) return '${s.id} follows ${prev.id}, which has not finished.';
  return null;
}

/// Whether [s] is a verification run of [original] by its link (direct successor or recorded follow-up chain).
bool isVerificationRunOf(ExecutionManager manager, Execution original, Execution s, Object? reviewAt) =>
    _verificationLinkProblem(manager, original, s, reviewAt, {}) == null;

/// The runs from [original]'s first verification run up to and including [s] (follows order).
List<Execution> verificationChain(ExecutionManager manager, Execution original, Execution s) {
  final out = <Execution>[];
  final seen = <String>{};
  Execution? cur = s;
  while (cur != null && cur.id != original.id && seen.add(cur.id)) {
    out.add(cur);
    cur = cur.followsExecutionId == null ? null : manager.get(cur.followsExecutionId!);
  }
  return out.reversed.toList();
}

/// [original]'s verification runs in order: its occupying successor, that run's occupying successor, and so on, while
/// each is a verification run of [original]. `beyond` is the first occupying successor that is not one (the project
/// moved on), or null.
({List<Execution> runs, Execution? beyond}) verificationRuns(ExecutionManager manager, Execution original, Object? reviewAt) {
  final runs = <Execution>[];
  var cur = original;
  while (true) {
    final next = occupyingSuccessor(manager, cur);
    if (next == null) return (runs: runs, beyond: null);
    if (!isVerificationRunOf(manager, original, next, reviewAt)) return (runs: runs, beyond: next);
    runs.add(next);
    cur = next;
  }
}

/// Why [s] is not a finished verification run of [original] reviewed at [reviewAt] that may supply evidence, or null.
String? successorLinkProblem(ExecutionManager manager, Execution original, Execution? s, Object? reviewAt) {
  if (s == null) return 'The named verification successor does not exist.';
  final link = _verificationLinkProblem(manager, original, s, reviewAt, {});
  if (link != null) return link;
  if (isActive(s.state) || !isFinishedWork(s)) return '${s.id} has not finished; only a finished successor can supply evidence.';
  if (s.state != ExecutionState.completed) return '${s.id} ended ${s.state.name}; only a completed successor can supply evidence.';
  if (manager.readEvidence(s) == null) return 'The evidence of ${s.id} is not finalized.';
  final chain = {for (final x in verificationChain(manager, original, s)) x.id};
  final between = manager
      .recent(original.projectId, limit: null)
      .where((x) => !chain.contains(x.id) && x.id != original.id && x.createdAt.isAfter(original.createdAt) && x.createdAt.isBefore(s.createdAt) && isFinishedWork(x));
  if (between.isNotEmpty) return '${between.first.id} ran between ${original.id} and ${s.id}, so the inputs cannot be bound to the original.';
  return null;
}

/// Top-level segments of a shell command, split on `;`, `&&` and newlines outside quotes, substitutions and
/// here-documents. A command with a here-document is one segment (its body is not shell).
List<String> commandSegments(String command) {
  if (RegExp(r'<<-?\s*[\x27"]?\w+').hasMatch(command)) return [_norm(command)];
  final out = <String>[];
  final b = StringBuffer();
  String? quote;
  var depth = 0;
  for (var i = 0; i < command.length; i++) {
    final ch = command[i];
    if (quote != null) {
      if (ch == '\\' && quote == '"' && i + 1 < command.length) {
        b.write(ch);
        b.write(command[++i]);
        continue;
      }
      if (ch == quote) quote = null;
      b.write(ch);
      continue;
    }
    if (ch == '\'' || ch == '"' || ch == '`') {
      quote = ch;
    } else if (ch == '(' || ch == '{') {
      depth++;
    } else if ((ch == ')' || ch == '}') && depth > 0) {
      depth--;
    } else if (depth == 0 && (ch == ';' || ch == '\n' || ch == '&' && i + 1 < command.length && command[i + 1] == '&')) {
      if (ch == '&') i++;
      out.add(b.toString());
      b.clear();
      continue;
    }
    b.write(ch);
  }
  out.add(b.toString());
  return [for (final s in out) if (_norm(s).isNotEmpty) _norm(s)];
}

String _norm(String s) => s.replaceAll(RegExp(r'\s+'), ' ').trim();

/// [segments] without changes of directory into the project root itself (`cd <root>`), which select no check.
List<String> _withoutRootCd(List<String> segments, String root) {
  final r = root.replaceFirst(RegExp(r'/+$'), '');
  return [
    for (final s in segments)
      if (!RegExp('^cd\\s+[\'"]?${RegExp.escape(r)}/?[\'"]?\$').hasMatch(s)) s,
  ];
}

/// [segment] in plain form: a trailing display filter (`| tail -N`, `| head -N`) and a stderr merge, which select only
/// what is shown, removed. Anything else (a pipe into another program, a redirect into a file) is kept and must be re-run.
String _plain(String segment) => segment
    .replaceFirst(RegExp(r'\s*\|\s*(tail|head)(\s+-n)?(\s+-?\d+)?\s*$'), '')
    .replaceAll(RegExp(r'\s+2>&1(?=\s|$)'), '')
    .trim();

/// A segment that only displays text: `echo` of a literal, or of the previous segment's exit status (`echo exit=$?`). It
/// runs nothing and selects no check, so a plain-form re-run leaves it out; the re-run's own status is observed directly.
bool _displayEcho(String segment) =>
    RegExp(r'''^echo(?:\s+(["']?)[^"'`$<>|;&()\\]*(?:\$\?)?[^"'`$<>|;&()\\]*\1)?\s*$''').hasMatch(_norm(segment));

/// A validator segment without its stdout redirect (`dart analyze > out.txt`): where the output went selects nothing, and
/// a re-run that prints it is the one the Bridge can read. Any other command keeps its redirect (the file is its product).
String _unredirected(String segment) => validationKind(segment) == null
    ? segment
    : _norm(segment.replaceAll(RegExp(r'\s*(?:\d?>>?\s*(?!&)\S+|&>\s*\S+)'), ''));

/// The plain-form segments of [command] a re-run must cover: root `cd`s and display echoes removed, each in plain form.
List<String> _plainSegments(String command, String root) => [
  for (final s in _withoutRootCd(commandSegments(command), root))
    if (!_displayEcho(s)) _plain(s),
];

/// A command with a pipeline, a compound list, a background job or an exit-status echo: its exit status does not belong
/// to one check.
bool _wrapped(String command, String root) =>
    _withoutRootCd(commandSegments(command), root).length > 1 || RegExp(r'(^|[^|])\|([^|]|$)|\|\||\$\?').hasMatch(command.replaceAll(RegExp(r"'[^']*'"), ''));

/// The commands a verification run must issue so the Bridge can verify [command] (an open item's full command): the
/// identical command when it is one plain command (a here-document script stays byte-for-byte), else each of its
/// plain-form segments as its own command. `problem` says why no re-run of it could ever be verified as its result: a
/// here-document combined with other commands, or a segment that stays a pipeline or status test in plain form.
({List<String> commands, String? problem}) plainRerunCommands(String command, String root) {
  final heredoc = RegExp(r'<<-?\s*[\x27"]?\w+').hasMatch(command);
  if (commandSegments(command).length == 1 && !_wrapped(command, root)) return (commands: [command.trim()], problem: null);
  if (heredoc) {
    return (
      commands: const <String>[],
      problem: 'Its command combines a here-document script with other commands (${_clipped(command)}), so no re-run can be verified as one result. Verify its parts in separate follow-ups, or explain it with explain_evidence.',
    );
  }
  final plain = [for (final s in _plainSegments(command, root)) _unredirected(s)];
  final wrapped = [for (final s in plain) if (_wrapped(s, root)) s];
  if (wrapped.isNotEmpty) {
    return (
      commands: const <String>[],
      problem: 'Part of its command stays a pipeline or status test in plain form (${wrapped.map(_clipped).join('; ')}), so no re-run can be verified as its result.',
    );
  }
  return (commands: plain, problem: null);
}

String _clipped(String x) {
  final one = _norm(x);
  return one.length > 120 ? '${one.substring(0, 120)}…' : one;
}

/// Paths inside the project that [command] names and that exist as files: the inputs the binding protects.
List<String> namedInputs(String command, String root) {
  final prefix = root.endsWith('/') ? root : '$root/';
  final out = <String>{};
  for (final m in RegExp(r'''[A-Za-z0-9_./-]*[A-Za-z0-9_-]\.[A-Za-z0-9]{1,8}\b''').allMatches(command)) {
    var p = m.group(0)!;
    if (p.startsWith(prefix)) p = p.substring(prefix.length);
    if (p.startsWith('/') || p.contains('..') || p.isEmpty) continue;
    try {
      if (File(resolveInside(root, p)).existsSync()) out.add(p);
    } catch (_) {}
  }
  return out.toList()..sort();
}

String _sha(List<int> bytes) => sha256.convert(bytes).toString();

/// The full command of the open item [target] (`ev_N` or `ev_N/step`) of [original]; throws when it is not an open
/// check or failed command, or its full command is not retained.
String originalItemCommand(Execution original, String target, List<Map<String, Object?>> originalChecks, ReviewEventIndex originalIx) {
  final parts = target.split('/');
  final eventId = parts.first, step = parts.length > 1 ? parts.sublist(1).join('/') : null;
  final event = originalIx.events.where((v) => v.id == eventId).firstOrNull;
  if (event == null) throw StateError('$eventId is not an event of ${original.id}.');
  final check = originalChecks.where((c) => 'ev_${c['seq']}' == eventId && c['step'] == step).firstOrNull;
  final String command;
  if (check != null) {
    if (!const ['failed', 'command_error', 'unknown'].contains(check['status'])) throw StateError('$target is ${check['status']}; only an open check is verified by a successor.');
    if (check['resolution'] != null) throw StateError('$target is already resolved in ${original.id}.');
    command = step != null ? '${check['command'] ?? ''}' : executionCommands(original)[event.toolUseId] ?? '${check['command'] ?? ''}';
  } else {
    if (step != null) throw StateError('$target is not a retained step of ${original.id}.');
    if (event.status != 'error') throw StateError('$eventId did not fail and is not an open check.');
    command = executionCommands(original)[event.toolUseId] ?? '';
  }
  if (command.isEmpty || command.endsWith('…')) throw StateError('The full command of $target is not retained.');
  return command;
}

/// One binding per open item of [original] ([items], `ev_N` or `ev_N/step`), naming the successor's checks and commands
/// that re-ran it: the identical command, else each plain-form segment's latest re-run. A segment nobody re-ran is simply
/// absent, so verification reports it; an item with no re-run at all gets an empty binding, reported the same way. The
/// Bridge only proposes; [verifySuccessorBinding] decides.
List<Map<String, Object?>> deriveSuccessorBindings({
  required Execution original,
  required Execution s,
  required String root,
  required List<String> items,
  required List<Map<String, Object?>> originalChecks,
  required ReviewEventIndex originalIx,
  required List<Map<String, Object?>> successorChecks,
  required ReviewEventIndex successorIx,
}) {
  final commands = executionCommands(s);
  // Every successor re-run with the command it ran: whole events, and retained steps by their own command.
  final runs = <(String, String)>[
    for (final ev in successorIx.events)
      if (commands[ev.toolUseId] case final c?) (ev.id, _norm(c)),
    for (final c in successorChecks)
      if (c['derived_from'] != null && c['step'] != null) ('ev_${c['seq']}/${c['step']}', _norm('${c['command']}')),
  ];
  String? latest(String command) {
    final want = _withoutRootCd([command], root);
    for (final r in runs.reversed) {
      if (_withoutRootCd([r.$2], root).join() == want.join() && want.isNotEmpty) return r.$1;
    }
    return null;
  }
  return [
    for (final item in items)
      () {
        String command;
        try {
          command = originalItemCommand(original, item, originalChecks, originalIx);
        } on StateError {
          return <String, Object?>{'original_event_id': item, 'replacement_event_ids': const <String>[]};
        }
        final whole = latest(_norm(command));
        var ids = whole != null
            ? [whole]
            : [
                for (final seg in _plainSegments(command, root))
                  ?(latest(seg) ?? latest(_unredirected(seg))),
              ];
        // A failed shell-plus-inline-script diagnostic is re-run as a corrected standalone check of its script.
        if (ids.isEmpty) {
          final d = scriptDiagnosticOf(command, root);
          final candidate = d == null || d.head.isEmpty || d.inputs.isEmpty ? null : correctedCheckCandidate(d, successorIx, commands, root);
          if (candidate != null) ids = [candidate.id];
        }
        return <String, Object?>{'original_event_id': item, 'replacement_event_ids': ids.toSet().toList()};
      }(),
  ];
}

/// Verifies one binding: [binding] names `original_event_id` (`ev_N` or `ev_N/step`) and `replacement_event_ids` in
/// [s]. [originalChecks] are the original's checks before any successor resolution; [successorChecks] the successor's
/// fully classified checks. Returns `valid`, `problems` and the `facts` the binding stands on. Only reads.
Map<String, Object?> verifySuccessorBinding({
  required Execution original,
  required Execution s,
  required String root,
  required Map binding,
  required List<Map<String, Object?>> originalChecks,
  required ReviewEventIndex originalIx,
  required List<Map<String, Object?>> successorChecks,
  required ReviewEventIndex successorIx,
  List<Execution> chain = const [],
}) {
  final problems = <String>[];
  final facts = <String, Object?>{};
  try {
    final target = '${binding['original_event_id'] ?? ''}';
    final originalCommand = originalItemCommand(original, target, originalChecks, originalIx);
    final planned = followupLinkOf(original, s)?['items'];
    if (planned is List && !planned.contains(target)) {
      throw StateError('${s.id} was planned to verify ${planned.join(', ')}, not $target.');
    }
    final ids = [for (final id in (binding['replacement_event_ids'] as List? ?? const [])) '$id'];
    if (ids.isEmpty) {
      throw StateError('No check or command in ${s.id} re-ran $target: neither its exact command, nor any of its plain-form segments${scriptDiagnosticOf(originalCommand, root)?.head.isNotEmpty == true ? ', nor a corrected standalone check of its inline script reading the same inputs' : ''}.');
    }
    final commands = executionCommands(s);
    // A failed diagnostic that combined shell commands with an inline script, replaced by one different command: it can
    // only be a corrected standalone check of that script, verified on its own terms.
    if (ids.length == 1 && !ids.single.contains('/') && scriptDiagnosticOf(originalCommand, root)?.head.isNotEmpty == true) {
      final rev = successorIx.events.where((v) => v.id == ids.single).firstOrNull;
      final rc = rev == null ? null : commands[rev.toolUseId];
      if (rev != null && rc != null && _norm(rc) != _norm(originalCommand)) {
        final te = originalIx.events.firstWhere((v) => v.id == target);
        String out(ReviewEventIndex ix, ReviewEvent ev) => '${ix.fullOutput(ev, 0, ev.outputChars ?? 0)?['text'] ?? ev.output ?? ''}';
        final v = verifyCorrectedStandaloneCheck(
          original: original,
          target: te,
          targetCommand: originalCommand,
          targetOutput: out(originalIx, te),
          run: s,
          replacement: rev,
          command: rc,
          output: out(successorIx, rev),
          root: root,
          chain: chain,
        );
        return {...v, 'facts': v['valid'] == true ? {...(v['facts'] as Map), 'successor': s.id} : const <String, Object?>{}};
      }
    }
    // Every replacement is judged on its own and every problem is reported, so one unverified check never hides an
    // unmatched segment or another failure of the same item.
    final replacements = <Map<String, Object?>>[];
    final named = <String>[];
    for (final id in ids) {
      final p = id.split('/');
      final rid = p.first, rstep = p.length > 1 ? p.sublist(1).join('/') : null;
      final rev = successorIx.events.where((v) => v.id == rid).firstOrNull;
      if (rev == null) {
        problems.add('$rid is not an event of ${s.id}.');
        continue;
      }
      final rc = successorChecks.where((c) => 'ev_${c['seq']}' == rid && c['step'] == rstep && (rstep == null) == (c['derived_from'] == null)).firstOrNull;
      final command = rstep != null ? '${rc?['command'] ?? ''}' : commands[rev.toolUseId] ?? '';
      if (command.isEmpty || command.endsWith('…')) {
        problems.add('The full command of $id is not retained.');
        continue;
      }
      named.add(command);
      try {
        if (rc != null) {
          // A failure is a replacement only when an audited explanation in the run verified it is the unchanged baseline
          // failure; it then resolves the original as a known baseline, never as passed.
          final resolution = rc['resolution'] as Map?;
          final baseline = rc['status'] == 'failed' && resolution?['classification'] == 'known_baseline' && resolution?['explanation_id'] != null;
          if (rc['status'] != 'passed' && !baseline) {
            throw StateError('$id in ${s.id} is ${rc['status']}, not a Bridge-verified pass or an explained unchanged baseline failure${rc['basis'] == null ? '' : ' (${rc['basis']})'}.');
          }
          final retained = rc['retained_file'];
          Map<String, Object?>? artifact;
          if (retained != null) {
            final f = File(resolveInside(root, '$retained'));
            if (!f.existsSync()) throw StateError('The retained output $retained of $id is missing.');
            artifact = {'path': '$retained', 'sha256': _sha(f.readAsBytesSync())};
          }
          replacements.add({
            'event_id': id,
            'kind': rc['kind'],
            'status': baseline ? 'known_baseline' : 'passed',
            if (baseline) 'explanation_id': resolution!['explanation_id'],
            'command': command,
            'retained_output': ?artifact,
          });
        } else {
          if (rstep != null) throw StateError('$id is not a retained step of ${s.id}.');
          if (rev.tool != 'Bash' || rev.status == 'error' || (rev.exitCode ?? 0) != 0) throw StateError('$id in ${s.id} did not succeed.');
          if (_wrapped(command, root)) throw StateError('$id in ${s.id} is a wrapped or compound command; its exit status is not one verified result. Re-run each command in plain form.');
          replacements.add({'event_id': id, 'kind': 'command', 'status': 'succeeded', 'command': command});
        }
      } on StateError catch (error) {
        problems.add(error.message);
      }
    }
    // The replacements must be the original command, or exactly its plain-form segments, each covered once.
    final want = _plainSegments(originalCommand, root);
    final have = [for (final c in named) ..._withoutRootCd([_norm(c)], root)];
    final whole = named.length == 1 && _norm(named.single) == _norm(originalCommand);
    if (!whole) {
      final remaining = [...have];
      final unmatched = <String>[];
      for (final w in want) {
        // A validator segment is covered by its re-run as written, or by the same validator printing its output.
        if (!remaining.remove(w) && !remaining.remove(_unredirected(w))) unmatched.add(w);
      }
      String clip(String x) => x.length > 120 ? '${x.substring(0, 120)}…' : x;
      if (unmatched.isNotEmpty) problems.add('No replacement re-ran: ${unmatched.map((x) => '"${clip(x)}"').join('; ')}.');
      if (remaining.isNotEmpty) problems.add('Replacements that are not part of the original command: ${remaining.map((x) => '"${clip(x)}"').join('; ')}.');
    }
    final inputs = namedInputs(originalCommand, root);
    // Every run from the original up to this one, not only this one: an earlier verification run that edited an input
    // would make this re-run check different inputs.
    for (final run in [...chain.where((x) => x.id != s.id), s]) {
      final touched = inputs.where(changedPaths(run).contains).toList();
      if (touched.isNotEmpty) problems.add('${run.id} changed inputs of $target before ${s.id} re-ran it: ${touched.take(5).join(', ')}.');
    }
    if (problems.isNotEmpty) return {'valid': false, 'problems': problems, 'facts': const <String, Object?>{}};
    facts.addAll({
      'original_event': target,
      'original_command_sha256': _sha(utf8.encode(originalCommand)),
      'successor': s.id,
      'match': whole ? 'identical_command' : 'plain_form_segments',
      'replacements': [
        for (final r in replacements)
          {
            for (final k in r.keys)
              if (k != 'command') k: r[k],
            'command_sha256': _sha(utf8.encode('${r['command']}')),
          },
      ],
      'inputs': inputs,
      'inputs_changed_by_successor': 0,
    });
  } on StateError catch (error) {
    problems.add(error.message);
  } on FileSystemException catch (error) {
    problems.add('A named artifact is missing or unreadable (${error.message}).');
  } on ArgumentError catch (error) {
    problems.add('A named path is not allowed: ${error.message}');
  }
  return {'valid': problems.isEmpty, 'problems': problems, 'facts': facts};
}

Object? _stable(Object? v) => v is Map ? {for (final k in (v.keys.map((k) => '$k').toList()..sort())) k: _stable(v[k])} : v is List ? [for (final i in v) _stable(i)] : v;

/// Re-verifies every recorded (and [candidates]) binding of [original] now. Each result carries the record, the binding,
/// `valid` and `problems`; a binding is valid only while its live facts equal the recorded ones.
Future<List<Map<String, Object?>>> currentSuccessorVerifications({
  required ExecutionManager manager,
  required Execution original,
  required String root,
  required Object? reviewAt,
  required List<Map<String, Object?>> originalChecks,
  required Future<List<Map<String, Object?>>> Function(Execution s) successorChecks,
  List<Map<String, Object?>> candidates = const [],
  bool includeRecorded = true,
}) async {
  final recorded = includeRecorded ? readSuccessorVerifications(original) : const <Map<String, Object?>>[];
  final records = [
    ...recorded,
    for (final c in candidates)
      if (!recorded.any((r) => r['id'] == c['id'])) c,
  ];
  if (records.isEmpty) return const [];
  final originalIx = ReviewEventIndex(original, root, const [])..catchUp();
  final out = <Map<String, Object?>>[];
  for (final record in records) {
    final s = manager.get('${record['successor_execution_id']}');
    final link = successorLinkProblem(manager, original, s, reviewAt);
    final checks = link == null ? await successorChecks(s!) : const <Map<String, Object?>>[];
    final ix = link == null ? (ReviewEventIndex(s!, root, const [])..catchUp()) : null;
    for (final b in (record['bindings'] as List? ?? const []).whereType<Map>()) {
      final v = link != null
          ? {'valid': false, 'problems': [link], 'facts': const {}}
          : verifySuccessorBinding(original: original, s: s!, root: root, binding: b, originalChecks: originalChecks, originalIx: originalIx, successorChecks: checks, successorIx: ix!, chain: verificationChain(manager, original, s));
      final recorded = b['facts'] as Map?;
      final same = v['valid'] != true || recorded == null || jsonEncode(_stable(recorded)) == jsonEncode(_stable(v['facts']));
      out.add({
        'id': record['id'],
        'successor_execution_id': record['successor_execution_id'],
        'original_event_id': b['original_event_id'],
        'replacement_event_ids': b['replacement_event_ids'],
        'valid': v['valid'] == true && same,
        'problems': [...(v['problems'] as List), if (!same) 'The retained evidence changed since this binding was recorded.'],
        'facts': v['facts'],
      });
    }
  }
  return out;
}

/// Whether a valid binding [v] stands on a replacement that failed with an explained, unchanged baseline failure.
bool _baselineBinding(Map<String, Object?> v) =>
    ((v['facts'] as Map)['replacements'] as List? ?? const []).any((r) => r is Map && r['status'] == 'known_baseline');

/// The resolution a valid binding gives the original's check or failed command.
Map<String, Object?> successorResolution(Map<String, Object?> v, String family) => {
  'event_id': '${v['successor_execution_id']}:${(v['replacement_event_ids'] as List).join('+')}',
  'classification': _baselineBinding(v) ? 'known_baseline' : 'corrected_and_verified',
  'basis': _baselineBinding(v)
      ? 'Audited successor verification ${v['id']}: the linked verification successor ${v['successor_execution_id']} re-ran ${(v['facts'] as Map)['match'] == 'identical_command' ? 'the identical command' : 'every segment of this command in plain form'} (${(v['replacement_event_ids'] as List).join(', ')}) with the inputs it names unchanged; it failed exactly as the earlier retained baseline did, which an audited explanation in that run verified. It is recorded as an inherited baseline failure, never as passed. The original result is unchanged.'
      : (v['facts'] as Map)['match'] == 'corrected_standalone_check'
      ? 'Audited successor verification ${v['id']}: the verification run ${v['successor_execution_id']} ran a corrected standalone check (${(v['replacement_event_ids'] as List).join(', ')}) of this diagnostic\'s crashed inline script; the Bridge verified it succeeded, only reads, and read the same inputs with the content the original read (${[for (final i in ((v['facts'] as Map)['inputs'] as List? ?? const []).whereType<Map>()) '${i['path']} sha256 ${'${i['sha256']}'.substring(0, 12)}…'].join(', ')}). The original failure stays in the history.'
      : 'Audited successor verification ${v['id']}: the linked verification successor ${v['successor_execution_id']} re-ran ${(v['facts'] as Map)['match'] == 'identical_command' ? 'the identical command' : 'every segment of this command in plain form'} (${(v['replacement_event_ids'] as List).join(', ')}) and the Bridge verified it passed, with the inputs it names unchanged. The original result is unchanged.',
  'family': family,
  'supersedes': v['original_event_id'],
  'successor_execution_id': v['successor_execution_id'],
  'successor_verification_id': v['id'],
};

/// Marks the original's checks covered by a valid binding with a `resolution`; a check keeps its status.
void applySuccessorVerifications(List<Map<String, Object?>> checks, List<Map<String, Object?>> verdicts) {
  for (final v in verdicts) {
    if (v['valid'] != true) continue;
    final parts = '${v['original_event_id']}'.split('/');
    final step = parts.length > 1 ? parts.sublist(1).join('/') : null;
    for (var i = 0; i < checks.length; i++) {
      final c = checks[i];
      if ('ev_${c['seq']}' != parts.first || c['step'] != step || c['resolution'] != null) continue;
      checks[i] = {...c, 'resolution': successorResolution(v, '${c['kind']}')};
    }
  }
}

/// [report] with each open failed command or check covered by a valid binding marked `corrected_and_verified` (or
/// `known_baseline`, when the re-run failed exactly as its explained baseline), naming the successor's check; every other item, and the raw history behind it, is unchanged.
ErrorReport withSuccessorVerifications(ErrorReport report, List<Map<String, Object?>> verdicts) {
  final valid = verdicts.where((v) => v['valid'] == true).toList();
  if (valid.isEmpty) return report;
  return ErrorReport([
    for (final x in report.items)
      () {
        if (x.classification != 'active_unresolved' && x.classification != 'unverified') return x;
        final step = x.evidence['step'];
        final v = valid.where((v) => v['original_event_id'] == (step == null ? x.eventId : '${x.eventId}/$step')).firstOrNull;
        if (v == null) return x;
        return ErrorItem(
          category: x.category,
          classification: _baselineBinding(v) ? 'known_baseline' : 'corrected_and_verified',
          title: x.title,
          eventId: x.eventId,
          evidence: x.evidence,
          resolution: successorResolution(v, x.category),
          key: x.key,
        )..origin = x.origin;
      }(),
  ], report.dropped);
}
