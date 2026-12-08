import 'monitor_classify.dart';
import 'monitor_event_model.dart';
import 'monitor_outcomes.dart'
    show normalizeTestPath, testScope, analyzerCovers;
import 'monitor_subagents.dart';
import 'monitor_updates.dart';

const _maxProblems = 300;
const _maxChecks = 400;

/// Problem categories; counters and the Problems panel use the same ones.
const problemTypes = [
  'verified_failure',
  'command_error',
  'tool_error',
  'permission_denial',
  'subagent_error',
  'claude_error',
];

/// Running totals and derived state for one execution, built only from the
/// events the parser produced. Every tool call id is counted once, so
/// replayed or duplicated events cannot inflate the numbers.
class ExecutionMetrics {
  int toolCalls = 0;
  int subagentToolCalls = 0;
  int shellCommands = 0;
  String? model;

  /// Auth source from Claude Code's init event ("none" = subscription).
  String? apiKeySource;
  MonitorEvent? finalEvent;
  MonitorEvent? lastEvent;

  /// The latest tool call: the last meaningful step while Claude thinks.
  MonitorEvent? lastTool;
  int turnsCompleted = 0;
  final Set<String> filesEditedByTools = {};
  final SubagentTracker subagents = SubagentTracker();

  /// Readable progress updates, built from the same deduplicated events.
  final ProgressFeed updates = ProgressFeed();
  final Map<String, MonitorEvent> _calls = {};
  final Set<String> _resolved = {};
  final Map<String, MonitorEvent> _running = {};
  final Map<String, Map<String, Object?>> _checks = {};

  /// Every shell command (bounded): command, start, exit code and status,
  /// so a milestone can name the command that is its evidence.
  final Map<String, Map<String, Object?>> commandRuns = {};
  final List<Map<String, Object?>> problems = [];
  final Map<String, int> problemCounts = {for (final t in problemTypes) t: 0};
  int problemsDropped = 0;
  int lastSeq = -1;

  void apply(MonitorEvent e) {
    if (e.seq <= lastSeq) return; // Replayed event.
    lastSeq = e.seq;
    if (e.kind != 'progress') lastEvent = e;
    subagents.apply(e);
    switch (e.kind) {
      case 'session':
        model = e.target;
        apiKeySource = e.status?.replaceFirst('auth:', '');
      case 'tool':
        final id = e.id;
        if (id != null && _calls.containsKey(id)) return;
        if (id != null) _calls[id] = e;
        lastTool = e;
        updates.apply(e);
        finalEvent = null; // Activity after a turn end starts a new turn.
        toolCalls++;
        if (e.agent != null) subagentToolCalls++;
        if (e.tool == 'Bash') shellCommands++;
        if (e.cat == 'edit' && e.target != null) {
          filesEditedByTools.add(e.target!);
        }
        if (id != null) _running[id] = e;
        if (id != null && e.tool == 'Bash') {
          commandRuns[id] = {
            'command': e.target,
            'ts': e.ts,
            'status': 'running',
          };
          if (commandRuns.length > _maxChecks) {
            commandRuns.remove(commandRuns.keys.first);
          }
        }
        if (id != null && const {'test', 'validate', 'build'}.contains(e.cat)) {
          _checks[id] = {
            'id': id,
            'seq': e.seq,
            'ts': e.ts,
            'command': e.target,
            'kind': e.cat,
            'agent': e.agent,
            'status': 'running',
          };
          if (_checks.length > _maxChecks) _checks.remove(_checks.keys.first);
        }
      case 'result':
        final ref = e.ref;
        if (ref != null && !_resolved.add(ref)) return;
        updates.apply(e);
        _running.remove(ref);
        commandRuns[ref]?.addAll({
          'status': e.status,
          'exit_code': e.exitCode,
          'end_ts': e.ts,
        });
        final check = _checks[ref];
        if (check != null) {
          check['dur_ms'] = e.durMs;
          check['result_seq'] = e.seq;
          check['exit_code'] = e.exitCode;
          if (e.status == 'denied') {
            check['status'] = 'denied';
          } else if (e.outcome != null) {
            check.addAll(e.outcome!.toJson());
          }
        }
        if (e.status == 'denied') {
          _problem('permission_denial', e);
        } else if (e.outcome?.status == 'failed') {
          _problem('verified_failure', e);
        } else if (e.outcome?.status == 'command_error' ||
            (e.status == 'error' && e.tool == 'Bash' && e.outcome == null)) {
          _problem('command_error', e);
        } else if (e.status == 'error' && e.outcome == null) {
          _problem('tool_error', e);
        }
      case 'message':
        finalEvent = null;
        updates.apply(e);
      case 'subagent':
        updates.apply(e);
        if (e.status == 'error') _problem('subagent_error', e);
      case 'final':
        updates.apply(e);
        finalEvent = e;
        turnsCompleted++;
        if (e.status == 'error') _problem('claude_error', e);
    }
  }

  void _problem(String type, MonitorEvent e) {
    problemCounts[type] = problemCounts[type]! + 1;
    if (problems.length >= _maxProblems) {
      problems.removeAt(0);
      problemsDropped++;
    }
    problems.add({
      'type': type,
      'seq': e.seq,
      'ts': e.ts,
      'tool': e.tool,
      'target': e.target,
      'agent': e.agent,
      'basis': e.outcome?.basis,
      'detail': e.detail == null || e.detail!.length <= 600
          ? e.detail
          : '${e.detail!.substring(0, 600)}…',
    });
  }

  /// Check runs. After the execution ended, runs that never got a result
  /// are reported as cancelled (task stopped) or unknown, never "running".
  List<Map<String, Object?>> checks({
    bool ended = false,
    bool cancelled = false,
  }) => [
    for (final c in _checks.values)
      if (ended && c['status'] == 'running')
        {
          ...c,
          'status': cancelled ? 'cancelled' : 'unknown',
          'basis': 'no result was recorded before the execution ended',
        }
      else
        c,
  ];

  /// Failures not followed by a verified pass of the same tests. A test
  /// failure is resolved only when every test file that failed (or that it
  /// ran, without per-file results, or the whole suite) later passed in one
  /// or more verified runs with a compatible name filter ([canResolve],
  /// [failureResolvedBy]); other kinds are resolved by a later pass of that
  /// kind.
  /// Only the latest unresolved failure per [checkKey] is listed.
  List<Map<String, Object?>> outstandingFailures(
    List<Map<String, Object?>> checks,
  ) {
    final out = <String, Map<String, Object?>>{};
    for (var i = 0; i < checks.length; i++) {
      final f = checks[i];
      if (f['status'] != 'failed' && f['status'] != 'command_error') continue;
      // Settled by an audited, currently valid explanation (applied before this list is used); never by a bare label.
      if ((f['resolution'] as Map?)?['explanation_id'] != null) continue;
      // The wrong tool for the project (`dart test` in a Flutter package) ran no test: listed as a wrong command with its
      // working equivalent, never as a failed check of the work (2026-11-24).
      if (f['wrong_command'] != null) continue;
      final later = checks.sublist(i + 1);
      if (failureResolvedBy(f, later) == null &&
          negativeControlFor(f, later) == null) {
        out[checkKey(f)] = f;
      }
    }
    return out.values.toList();
  }

  /// The tool call running now (main session first), or null.
  MonitorEvent? get runningTool {
    MonitorEvent? latest(bool main) {
      final list = _running.values.where((e) => (e.agent == null) == main);
      return list.isEmpty ? null : list.reduce((a, b) => a.seq > b.seq ? a : b);
    }

    return latest(true) ?? latest(false);
  }

  int get runningTools => _running.length;

  MonitorEvent? get lastToolEvent =>
      _calls.values.isEmpty ? null : _calls.values.last;

  /// Phase inferred from the running tool, else the last tool category.
  String? phase() => phaseOf(runningTool?.cat) ?? phaseOf(lastToolEvent?.cat);

  Map<String, Object?> counts(List<Map<String, Object?>> checks) {
    int n(String status) => checks.where((c) => c['status'] == status).length;
    return {
      'model': model,
      'api_key_source': apiKeySource,
      'tool_calls': toolCalls,
      'subagent_tool_calls': subagentToolCalls,
      'subagents_started': subagents.started,
      'subagents_running': subagents.running,
      'shell_commands': shellCommands,
      'files_edited_by_tools': filesEditedByTools.length,
      'checks': checks.length,
      'checks_passed': n('passed'),
      'checks_failed': n('failed'),
      'checks_unknown': n('unknown'),
      'checks_running': n('running'),
      'checks_cancelled': n('cancelled'),
      'checks_command_error': n('command_error'),
      'checks_denied': n('denied'),
      'command_errors': problemCounts['command_error'],
      'tool_errors': problemCounts['tool_error'],
      'permission_denials': problemCounts['permission_denial'],
      'problems': problemCounts.values.fold<int>(0, (a, b) => a + b),
      'problem_counts': problemCounts,
      'turns_completed': turnsCompleted,
    };
  }
}

/// What a check covered. When the runner reported per-file results
/// (`files`), those are the coverage: the command text may name source
/// files, a selection or nothing at all. Otherwise the scope computed from
/// the complete command when it ran ([testScope]). A check without either
/// whose stored command was clipped covers nothing it can prove: it never
/// counts as a whole-suite run.
({Set<String> files, Set<String> dirs, String? name, bool known, String? cwd, Set<String>? ids, Set<String>? dirIds}) _coverage(
  Map<String, Object?> c,
) {
  final command = '${c['command'] ?? ''}';
  final scope = (c['scope'] as Map?) ?? _legacyScope(command);
  final name = scope?['name'] as String?;
  final cwd = scope?['cwd'] as String?;
  final reported = c['files'];
  if (reported is Map) {
    return (
      files: {for (final k in reported.keys) normalizeTestPath('$k')},
      dirs: const {},
      name: name,
      known: true,
      cwd: cwd,
      // Runner-reported names carry no proven package identity here (see _provenReported); the command-scope path must not use them.
      ids: null,
      dirIds: null,
    );
  }
  if (scope == null || scope['known'] == false) {
    return (files: const {}, dirs: const {}, name: name, known: false, cwd: cwd, ids: null, dirIds: null);
  }
  return (
    files: {...(scope['files'] as List).cast<String>()},
    dirs: {...(scope['dirs'] as List).cast<String>()},
    name: name,
    known: true,
    cwd: cwd,
    ids: scope['ids'] is List ? {...(scope['ids'] as List).cast<String>()} : null,
    dirIds: scope['dir_ids'] is List ? {...(scope['dir_ids'] as List).cast<String>()} : null,
  );
}

/// Whether the verified check [c] ran the test [file]: the runner's own per-file verdict when it gave one, else a scope
/// naming the file, a directory that contains it, or the whole suite. A check whose scope is unknown covers nothing.
bool checkCoversTestFile(Map<String, Object?> c, String file) {
  final target = normalizeTestPath(file);
  final s = _coverage(c);
  if (!s.known) return false;
  final reported = _reported(c, c['status'] == 'passed' ? 'pass' : 'fail');
  if (reported != null) return reported.contains(target);
  if (s.files.isEmpty && s.dirs.isEmpty) return c['full_suite'] == true || c['files'] is! Map;
  return s.files.contains(target) || s.dirs.any((d) => target.startsWith(d.endsWith('/') ? d : '$d/'));
}

/// The scope of a check recorded before scopes were stored: from its
/// command text, unless that text was clipped (then unknown).
Map<String, Object?>? _legacyScope(String command) =>
    command.endsWith('…') ? null : testScope(command);

/// Files of [c] the runner reported with [result], or null without
/// per-file results.
Set<String>? _reported(Map<String, Object?> c, String result) {
  final reported = c['files'];
  if (reported is! Map) return null;
  return {
    for (final MapEntry(:key, :value) in reported.entries)
      if (value == result) normalizeTestPath('$key'),
  };
}

/// Whether [c] can resolve an earlier failure: a verified pass, or a
/// verified failing run with the runner's own per-file results (a mixed
/// run's passing files count, its failing files never do). A cancelled,
/// incomplete or unknown run proves nothing, and a negative control never
/// does: the tests it ran failed, as it asserted.
bool canResolve(Map<String, Object?> c) =>
    c['negative_control'] == null &&
    (c['status'] == 'passed' ||
        (c['status'] == 'failed' && c['kind'] == 'test' && c['files'] is Map));

/// The later check that completes the verified coverage of failure [f] (so
/// resolves it), or null while it is unresolved. [later] are the checks
/// after [f], in order; only those [canResolve] accepts are considered.
Map<String, Object?>? failureResolvedBy(
  Map<String, Object?> f,
  Iterable<Map<String, Object?>> later,
) {
  // A negative control that was not confirmed is corrected only by a
  // confirmed run of the same control ([negativeControlFor]), never by an
  // ordinary pass of its file.
  if (f['negative_control'] != null) return null;
  // A failing test file this execution moved or deleted cannot be shown covered by a later run that never executes it; only
  // an audited exact pairing with regression tests (explain_evidence kind superseded_probe) resolves it.
  if (f['removed_test_files'] is List && (f['removed_test_files'] as List).isNotEmpty) return null;
  final candidates = later.toList();
  final analyzer = f['analyzer'] as Map?;
  Map<String, Object?>? analyzerPass;
  if (analyzer != null && analyzer['status'] != 'passed') {
    analyzerPass = candidates
        .where(
          (p) =>
              p['analyzer'] is Map &&
              analyzerCovers(analyzer, p['analyzer'] as Map),
        )
        .firstOrNull;
    if (analyzerPass == null) {
      // The run failed on its TESTS alone and its analyzer gave no verdict (unknown, never a verified failure): that
      // analyzer part is an unknown item of its own and cannot keep the test failure open once a later verified pass
      // covers the same tests (2026-11-23). A verified analyzer failure still needs a later analyzer pass.
      final testsOnly = f['kind'] == 'test' && f['failure_family'] == 'test' && analyzer['status'] != 'failed';
      if (!testsOnly) return null;
    } else if (f['kind'] != 'test') {
      return analyzerPass;
    }
  }
  if (analyzerPass != null) {
    // The failure was the analyzer's alone: the same run's test runner
    // reported a complete pass with zero failures. No test needs covering.
    if (f['failure_family'] == 'analyzer' && _testsPassedInRun(f)) {
      return analyzerPass;
    }
  }
  final passes = candidates.where(canResolve);
  if (f['kind'] != 'test') {
    // A retained-step failure of a project validator (no analyzer, not a test, e.g. a guard script) is covered only by a
    // later pass of the identical command (2026-11-25): "any later validator passed" never clears it.
    String commandOf(Map<String, Object?> x) => '${x['recorded_command'] ?? x['command']}'.trim();
    final generic = f['derived_from'] != null && analyzer == null;
    return passes
        .where((p) => p['kind'] == f['kind'] && p['status'] == 'passed' && (!generic || commandOf(p) == commandOf(f)))
        .firstOrNull;
  }
  final fs = _coverage(f);
  // A test failure is cleared only for a PROVEN identity: which files, in which package. A record with no directory (an old
  // record, a null or unknown cwd, a runner whose directory was never tracked) proves nothing, however its file names look, so it
  // stays open. Independently retained identity is accepted: the tracked start directory with identities, or a runner manifest
  // bound to the execution (`files_root`). Names, a missing directory on both sides and a bare `full_suite` flag are not identity.
  final need = <({String id, String root})>[];
  final failedReported = _provenReported(f, 'fail');
  if (f['files'] is Map && failedReported == null) return null;
  if (failedReported != null && failedReported.isNotEmpty) {
    final root = f['files_root'] == '.' ? '.' : fs.cwd;
    if (root == null || root == '(unknown)') return null;
    for (final id in failedReported) {
      need.add((id: id, root: root));
    }
  } else {
    final root = fs.cwd;
    if (!fs.known || root == null || root == '(unknown)' || fs.ids == null) {
      // The command text proves no scope (a heredoc, two runner invocations, a variable), but the failing run's own
      // test-runner output named every failing test file, its count matching the runner's summary, in a proven directory
      // (`runner_failed`, see validationOutcome): those files are what a later verified pass must cover.
      final listed = (f['scope'] as Map?)?['runner_failed'];
      if (listed is! Map || listed['cwd'] is! String || listed['ids'] is! List || (listed['ids'] as List).isEmpty) return null;
      for (final id in listed['ids'] as List) {
        need.add((id: '$id', root: listed['cwd'] as String));
      }
    } else if (fs.ids!.isEmpty && fs.dirIds!.isEmpty) {
      need.add((id: '(suite)', root: root));
    } else {
      for (final id in [...fs.ids!, ...fs.dirIds!]) {
        need.add((id: id, root: root));
      }
    }
  }
  for (final p in passes.where((p) => p['kind'] == 'test')) {
    final ps = _coverage(p);
    if (!ps.known && p['files'] is! Map) continue;
    if (ps.name != null && ps.name != fs.name) continue;
    if (p['status'] != 'passed' && p['files'] is! Map) continue;
    if (p['files'] is Map) {
      // Per-file results count only with a proven root; the runner's own full-suite flag covers only that runner root.
      final passed = _provenReported(p, 'pass');
      if (passed == null) continue;
      final suite = p['status'] == 'passed' && p['full_suite'] == true && p['files_root'] == '.';
      need.removeWhere((t) => passed.contains(t.id) || suite && t.root == '.');
      if (need.isEmpty) return p;
      continue;
    }
    // The whole suite of one package: a run with no file and no directory whose own directory is proven. It covers only targets
    // of that same package. An explicit list covers by proven identity only; an unproven one covers nothing.
    final cwd = ps.cwd;
    final suiteRoot = ps.files.isEmpty && ps.dirs.isEmpty && cwd != null && cwd != '(unknown)' ? cwd : null;
    final ids = ps.ids, dirIds = ps.dirIds;
    final explicit = suiteRoot == null && ids != null && dirIds != null && cwd != null && cwd != '(unknown)';
    if (suiteRoot == null && !explicit) continue;
    need.removeWhere((t) {
      if (suiteRoot != null) return t.root == suiteRoot;
      if (t.id == '(suite)') return false;
      return ids!.contains(t.id) || dirIds!.any((d) => t.id == d || t.id.startsWith('$d/'));
    });
    if (need.isEmpty) return p;
  }
  return null;
}

/// Per-file results a check carries with PROVEN identities: resolved against the tracked start directory (`scope.reported`), or
/// project-root identities from a runner manifest bound to the execution (`files_root`). Null when neither exists.
Set<String>? _provenReported(Map<String, Object?> c, String result) {
  final files = c['files'];
  if (files is! Map) return null;
  final scope = c['scope'];
  if (scope is Map && scope['reported'] is Map) {
    return {for (final e in (scope['reported'] as Map).entries) if (e.value == result) '${e.key}'};
  }
  if (c['files_root'] == '.') {
    // Exactly as the manifest-proven runner named them (relative to its root), only a leading ./ removed: never reduced to test/.
    return {
      for (final e in files.entries)
        if (e.value == result) '${e.key}'.replaceFirst(RegExp(r'^(?:\./)+'), ''),
    };
  }
  return null;
}

/// Whether the test failure [f] carries a proven identity that a later pass could cover. False for old records and for a null,
/// missing or unknown directory; the status surfaces use it to explain why such a failure cannot be cleared.
bool testIdentityProven(Map<String, Object?> f) {
  if (f['kind'] != 'test') return true;
  final reported = _provenReported(f, 'fail');
  if (f['files'] is Map && reported != null && reported.isNotEmpty) return f['files_root'] == '.' || _coverage(f).cwd != null && _coverage(f).cwd != '(unknown)';
  if (f['files'] is Map && reported == null) return false;
  final fs = _coverage(f);
  return fs.known && fs.cwd != null && fs.cwd != '(unknown)' && fs.ids != null;
}

/// The runner's own verdict inside a combined command: passed with a
/// positive count and zero failures.
bool _testsPassedInRun(Map<String, Object?> c) {
  final t = c['tests'];
  return t is Map &&
      t['status'] == 'passed' &&
      t['failed'] == 0 &&
      ((t['passed'] as int?) ?? 0) > 0;
}

/// The later negative control that accounts for failure [f], or null.
///
/// Only the Bridge's own `bridge_test expect-fail` run counts, verified
/// against the manifest its runner wrote: it confirmed that named tests of
/// one file fail, each for the stated reason. It accounts for [f] when every
/// test [f]'s per-file report shows failing is among them. A failure is
/// never expected because of how a command, a description or Claude Code
/// names it, and a failure without per-test names cannot be matched.
///
/// For a negative control that was not confirmed, a later confirmed run of
/// the same control (same file and name) is its correction.
Map<String, Object?>? negativeControlFor(
  Map<String, Object?> f,
  Iterable<Map<String, Object?>> later,
) {
  if (f['kind'] != 'test') return null;
  final own = f['negative_control'] as Map?;
  final failing = {
    for (final t in (f['failing_tests'] as List?) ?? const []) '$t',
  };
  for (final c in later) {
    final nc = c['negative_control'] as Map?;
    if (nc == null || nc['verified'] != true || nc['confirmed'] != true) {
      continue;
    }
    final file = normalizeTestPath('${nc['file']}');
    if (own != null) {
      if (normalizeTestPath('${own['file']}') == file &&
          own['name'] == nc['name']) {
        return c;
      }
      continue;
    }
    final expected = {
      for (final t in (nc['tests'] as List?) ?? const []) '$file: $t',
    };
    if (failing.isNotEmpty && expected.containsAll(failing)) return c;
  }
  return null;
}

/// What a check covered: for tests, the test files and name filter (or the
/// whole suite); for other kinds, the kind itself.
String checkKey(Map<String, Object?> c) {
  if (c['kind'] != 'test' && c['analyzer'] is Map) {
    final a = c['analyzer'] as Map;
    return 'analyze:${a['cwd']}:${a['paths']}';
  }
  if (c['kind'] != 'test') return '${c['kind']}';
  final s = _coverage(c);
  final files = (s.files.isEmpty ? s.dirs : s.files).toList()..sort();
  return 'test:${files.isEmpty ? '(suite)' : files.join(',')}'
      '${s.name == null ? '' : ' name=${s.name}'}';
}

/// A check the tool result could not judge (or that failed) is covered by a LATER verified pass of the same family and scope
/// that the Bridge itself read from a retained validator output ([retained], the derived checks). Mutates [checks] by adding a
/// `resolution`; the earlier check keeps its raw status, and a later failure or an uncovered scope resolves nothing.
void supersedeByRetainedPasses(List<Map<String, Object?>> checks, List<Map<String, Object?>> retained) {
  for (var i = 0; i < checks.length; i++) {
    final c = checks[i];
    // A failure read from a retained step is covered by the same rule as any other (2026-11-25): a later verified pass of
    // the same family and scope. An unknown retained step stays as it is (it proves nothing either way).
    if (c['resolution'] != null || !const ['failed', 'command_error', 'unknown'].contains(c['status'])) continue;
    if (c['derived_from'] != null && c['status'] == 'unknown') continue;
    // Candidates are the Bridge's own retained steps together with the ordinary later checks: a failure may need an analyzer pass
    // from one and the test pass read from a retained file from the other. Order is by transcript sequence, never list position.
    // The identical-command rule for a plain validator step lives in [failureResolvedBy] (2026-11-25).
    final by = failureResolvedBy(c, [for (final d in checks) if (d['status'] == 'passed' && (d['seq'] as int) > (c['seq'] as int)) d]);
    if (by == null) continue;
    checks[i] = {
      ...c,
      'resolution': {
        'event_id': 'ev_${by['seq']}',
        'step': by['step'],
        'classification': 'corrected_and_verified',
        'basis': 'A later passing run that the Bridge read from the retained validator output ${by['retained_file']} covers the same family and scope; the earlier result stays as recorded.',
        'family': c['failure_family'] ?? c['kind'],
        'supersedes': 'ev_${c['seq']}',
      },
    };
  }
}
