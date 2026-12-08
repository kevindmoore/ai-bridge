import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../execution/execution.dart';
import '../monitor/monitor_metrics.dart'
    show checkKey, failureResolvedBy, negativeControlFor;
import '../monitor/monitor_outcomes.dart' show executableCommand;
import '../security/redact.dart';
import 'review_events.dart';
import 'bridge_constants.dart';
import 'evidence_explanations.dart';
import 'lineage.dart' show isFinishedWork;
import 'recovered_edit.dart';

const errorClassifications = [
  'active_unresolved',
  'corrected_and_verified',
  'expected_safety_restriction',
  'expected_negative_control',
  'known_baseline',
  'unverified',
  'explained_diagnostic',
];

const errorCategories = [
  'test_failure',
  'analyzer_error',
  'build_failure',
  'shell_command_failure',
  'diagnostic_command_failure',
  'tool_error',
  'permission_denial',
  'application_exception',
  'subagent_error',
  'claude_error',
  'claude_stderr',
  'authentication_failure',
  'process_interruption',
  'timeout',
  'execution_failure',
];

final _exception = RegExp(
  r'Unhandled exception|Traceback \(most recent call last\)|^#0\s+\S|'
  r'\b\w+(Exception|Error): ',
  multiLine: true,
);
final _stderrError = RegExp(
  r'\b(error|fatal|exception|panic|traceback)\b',
  caseSensitive: false,
);

class ErrorItem {
  ErrorItem({
    required this.category,
    required this.classification,
    required this.title,
    this.eventId,
    this.evidence = const {},
    this.resolution,
    String? key,
  }) : key = key ?? '$category:${evidence['target'] ?? title}';

  /// What the problem is about (test scope, command or category), used to
  /// tell problems carried over from the previous execution from new ones.
  final String key;

  /// `new` or `carried_over` for active unresolved problems, compared with
  /// the project's previous finished execution; null when not compared.
  String? origin;

  final String category;
  final String classification;
  final String title;
  final String? eventId;
  final Map<String, Object?> evidence;
  final Map<String, Object?>? resolution;

  Map<String, Object?> toJson({bool brief = false}) => {
    'category': category,
    'classification': classification,
    'title': title,
    'event_id': ?eventId,
    'origin': ?origin,
    if (!brief) 'evidence': evidence,
    'resolution': ?resolution,
  };
}

class ErrorReport {
  ErrorReport(this.items, this.dropped);
  final List<ErrorItem> items;
  final int dropped;

  Map<String, int> counts() => {
    for (final c in errorClassifications)
      c: items.where((x) => x.classification == c).length,
  };

  Map<String, int> categoryCounts() => {
    for (final c in errorCategories)
      if (items.any((x) => x.category == c))
        c: items.where((x) => x.category == c).length,
  };
}

/// Classifies every problem the bridge observed for [e]. A problem is
/// "corrected" only when a later run the bridge itself observed supersedes
/// it, never because Claude Code says it fixed it.
Future<ErrorReport> classifyErrors({
  required Execution e,
  required ProjectConfig? project,
  required List<Map<String, Object?>> checks,
  required List<Map<String, Object?>> outstanding,
  required List<Map<String, Object?>> problems,
  required int problemsDropped,
  required ReviewEventIndex events,
}) async {
  final items = <ErrorItem>[];
  final evs = events.events;
  final explanations =
      project == null || isActive(e.state) || !isFinishedWork(e)
      ? const <Map<String, Object?>>[]
      : currentExplanations(e, project.path, checks, events);
  ReviewEvent? eventFor(Object? seq) => seq is! int
      ? null
      : evs.where((x) => x.resultSeq == seq || x.seq == seq).firstOrNull;
  Map<String, Object?>? checkFor(Object? seq) => checks
      .where((c) => c['result_seq'] == seq || c['seq'] == seq)
      .firstOrNull;
  final outstandingSeqs = {
    for (final o in outstanding) o['result_seq'] ?? o['seq'],
  };
  final finals = evs.where((x) => x.kind == 'final').toList();
  // Unresolved failures of the same tests seen again later: one problem,
  // reported once on its latest occurrence (never as corrected).
  final repeats = <String, List<String>>{};

  for (final p in problems) {
    final type = p['type'];
    final ev = eventFor(p['seq']);
    final check = checkFor(p['seq']);
    final evidence = <String, Object?>{
      'tool': p['tool'],
      'target': p['target'],
      'exit_code': ?ev?.exitCode,
      'basis': ?p['basis'],
      'detail': p['detail'],
      'subagent': ?p['agent'],
    };
    final detail = '${p['detail'] ?? ''}';
    switch (type) {
      case 'verified_failure':
        final kind = check?['kind'];
        // A combined test + analyzer command whose runner reported zero
        // failures failed on the analyzer alone: never a test failure.
        final analyzerOnly = check?['failure_family'] == 'analyzer';
        final category = analyzerOnly
            ? 'analyzer_error'
            : switch (kind) {
                'validate' => 'analyzer_error',
                'build' => 'build_failure',
                _ => 'test_failure',
              };
        final key = check?['result_seq'] ?? check?['seq'] ?? p['seq'];
        final artifact = check?['artifact'] as Map?;
        final baseline = artifact?['baseline'] as Map?;
        String classification;
        Map<String, Object?>? resolution;
        final later = check == null
            ? const <Map<String, Object?>>[]
            : checks.where(
                (c) =>
                    ((c['seq'] as int?) ?? 0) > ((check['seq'] as int?) ?? 0),
              );
        // The same rules outstandingFailures applied: the later verified
        // pass that completes this failure's coverage, or the verified
        // negative control that accounts for it.
        final by = check == null ? null : failureResolvedBy(check, later);
        final control = check == null || by != null
            ? null
            : negativeControlFor(check, later);
        // A currently valid audited explanation that resolves the check: a superseded probe, or the owner's own mark that a
        // later passing check of the same run covers it (2026-11-24). Both keep the raw failure listed.
        final probe =
            check?['resolution'] is Map &&
                const {'superseded_probe', 'owner_marked_covered'}.contains((check!['resolution'] as Map)['explanation_kind'])
            ? Map<String, Object?>.from(check['resolution'] as Map)
            : null;
        final inheritedByExplanation =
            check?['resolution'] is Map &&
                (check!['resolution'] as Map)['classification'] ==
                    'known_baseline'
            ? Map<String, Object?>.from(check['resolution'] as Map)
            : null;
        if (inheritedByExplanation != null) {
          // The raw failure and its failed gate stay as recorded; an audited, exact identity comparison says it is inherited.
          classification = 'known_baseline';
          resolution = inheritedByExplanation;
        } else if (probe != null) {
          // An audited, currently valid explanation: the raw failure stays listed, as corrected by the paired regressions.
          classification = 'corrected_and_verified';
          resolution = probe;
        } else if (check?['wrong_command'] is Map && by == null) {
          // The wrong tool for the project ran no test: not a failed check of the work; the working equivalent is named.
          classification = 'unverified';
        } else if (check != null &&
            check['status'] != 'failed' &&
            check['status'] != 'command_error') {
          // The run's verdict could not be confirmed after all (for example
          // a negative-control claim its manifest does not back).
          classification = 'unverified';
        } else if (!outstandingSeqs.contains(key) &&
            control != null &&
            check?['negative_control'] == null) {
          final nc = control['negative_control'] as Map;
          classification = 'expected_negative_control';
          resolution = {
            'event_id': 'ev_${control['seq']}',
            'expected_failures': nc['tests'],
            'basis':
                'The Bridge\'s own negative-control run (bridge_test '
                'expect-fail, run ${nc['run']}) confirmed that these tests of '
                '${nc['file']} fail for the stated reason "${nc['reason']}".',
          };
        } else if (!outstandingSeqs.contains(key) &&
            by == null &&
            control == null &&
            check != null) {
          // Not resolved: a later failure of the same tests is the one
          // outstanding ([ExecutionMetrics.outstandingFailures] keeps the
          // latest per subject). Reported there, as an earlier occurrence.
          (repeats[checkKey(check)] ??= []).add(ev?.id ?? 'ev_$key');
          continue;
        } else if (!outstandingSeqs.contains(key)) {
          classification = 'corrected_and_verified';
          final run = (by ?? control)?['test_run'];
          resolution = {
            'event_id': switch (by ?? control) {
              final b? => 'ev_${b['seq']}',
              null => null,
            },
            'covered': ?by?['files'],
            if (control == null) ...{
              'supersedes': ev?.id ?? 'ev_$key',
              'family': analyzerOnly ? 'analyzer' : (kind ?? 'test'),
            },
            'basis': control != null
                ? 'A later run of the same negative control confirmed it.'
                : 'A later verified passing run covers the same '
                      '${kind == 'test' ? 'tests' : 'check'} '
                      '(${by?['basis'] ?? 'verified pass'}'
                      '${run == null ? '' : '; per-file results of bridge_test run $run, inputs unchanged while it ran'}).',
          };
        } else {
          // Names alone never verify a baseline: a configured list that matches the failing names is shown below as an
          // unverified claim; the failure stays unresolved until an audited explanation binds it to retained baseline evidence.
          classification = 'active_unresolved';
        }
        items.add(
          ErrorItem(
            category: category,
            classification: classification,
            title:
                '${analyzerOnly ? 'analyzer' : (kind ?? 'test')} failed: ${_clip(executableCommand('${check?['command'] ?? p['target']}'), 140)}',
            key: check == null ? null : checkKey(check),
            eventId: ev?.id,
            evidence: {
              ...evidence,
              'passed': ?check?['passed'],
              'failed': ?check?['failed'],
              'failure_family': ?check?['failure_family'],
              'tests': ?check?['tests'],
              'baseline': ?baseline,
              if (baseline?['verified'] == true && ((baseline?['new_failures'] as List?) ?? const []).isEmpty)
                'unverified_baseline_claim': 'Every failing test is listed in ${baseline?['file']}; names alone do not verify a baseline, so this does not clear the failure.',
            },
            resolution: resolution,
          ),
        );
      case 'command_error' || 'tool_error':
        final timedOut = detail.contains('Command timed out');
        final category = timedOut
            ? 'timeout'
            : _exception.hasMatch(detail)
            ? 'application_exception'
            : (type == 'command_error'
                  ? 'shell_command_failure'
                  : 'tool_error');
        final retry = ev == null ? null : _laterSuccess(ev, evs);
        final recovered =
            retry != null ||
                ev == null ||
                project == null ||
                type != 'command_error'
            ? null
            : recoveredEdit(
                ev,
                evs,
                (x) =>
                    '${events.fullOutput(x, 0, x.outputChars ?? 0)?['text'] ?? x.output ?? ''}',
                checks,
                project.path,
              );
        final explained = ev == null
            ? null
            : explanationOfEvent(explanations, ev.id);

        items.add(
          ErrorItem(
            category: explained?['kind'] == 'baseline_findings_unchanged'
                ? category
                : explained != null
                ? ErrorClassifications.diagnosticCommandFailure
                : category,
            classification: explained?['kind'] == 'baseline_findings_unchanged'
                ? ErrorClassifications.knownBaseline
                : explained?['kind'] == 'superseded_artifact_command'
                ? ErrorClassifications.correctedAndVerified
                : explained != null
                ? ErrorClassifications.explainedDiagnostic
                : retry != null || recovered != null
                ? ErrorClassifications.correctedAndVerified
                : ErrorClassifications.unverified,
            title:
                '${p['tool'] ?? 'Tool'} failed: ${_clip('${p['target'] ?? ''}', 140)}',
            eventId: ev?.id,
            evidence: evidence,
            resolution: explained?['kind'] == 'baseline_findings_unchanged'
                ? {
                    'event_id': explained!['id'],
                    'classification': ErrorClassifications.knownBaseline,
                    'explanation_id': explained['id'],
                    'basis':
                        'Audited explanation ${explained['id']}: the guard\'s ${(explained['facts'] as Map)['findings']} findings equal the earlier retained findings ${(explained['facts'] as Map)['baseline_path']} line for line, over files this execution did not change. The guard stays failed.',
                    'facts': explained['facts'],
                  }
                : explained?['kind'] == 'superseded_artifact_command'
                ? {
                    'event_id':
                        (explained!['facts'] as Map)['replacement_event'],
                    'classification': ErrorClassifications.correctedAndVerified,
                    'explanation_id': explained['id'],
                    'basis':
                        'Audited explanation ${explained['id']}: the shell refused to parse this command, so none of it ran; the later ${(explained['facts'] as Map)['replacement_event']} wrote the same report from the same inputs and the report records their current sha256. The failure stays in the raw history.',
                    'facts': explained['facts'],
                  }
                : explained != null
                ? {
                    'event_id': explained['id'],
                    'classification': ErrorClassifications.explainedDiagnostic,
                    'explanation_id': explained['id'],
                    'basis':
                        'Audited explanation ${explained['id']}: a read-only inline inspection that crashed in its own script; the inputs it read are recorded as consumed by the bound retained artifacts, and the named checks passed.',
                    'facts': explained['facts'],
                  }
                : retry == null
                ? recovered
                : {
                    'event_id': retry.id,
                    'basis': retry.tool == 'Bash'
                        ? 'The identical command later exited 0.'
                        : 'A later ${retry.tool} call on the same target succeeded.',
                  },
          ),
        );
      case 'permission_denial':
        items.add(
          ErrorItem(
            category: 'permission_denial',
            classification: 'expected_safety_restriction',
            title:
                'Permission denied (${denialKind('${p['target'] ?? ''}')}): '
                '${_clip('${p['target'] ?? p['tool']}', 140)}',
            eventId: ev?.id,
            evidence: {
              ...evidence,
              'denial_kind': denialKind('${p['target'] ?? ''}'),
              'needs_user': denialNeedsUser('${p['target'] ?? ''}'),
            },
          ),
        );
      case 'subagent_error':
        items.add(
          ErrorItem(
            category: 'subagent_error',
            classification: ErrorClassifications.unverified,
            title: 'Subagent failed: ${_clip(detail, 140)}',
            eventId: ev?.id,
            evidence: evidence,
          ),
        );
      case 'claude_error':
        final last = finals.isNotEmpty && ev != null && finals.last == ev;
        final explained = ev == null
            ? null
            : explanationOfEvent(explanations, ev.id);
        items.add(
          ErrorItem(
            category: 'claude_error',
            classification: explained?['kind'] == 'post_check_stream_interruption'
                ? ErrorClassifications.explainedDiagnostic
                : last && e.state == ExecutionState.failed
                ? 'active_unresolved'
                : 'unverified',
            title: 'Claude Code turn ended with an error',
            eventId: ev?.id,
            evidence: evidence,
            resolution: explained?['kind'] == 'post_check_stream_interruption'
                ? {
                    'event_id': explained!['id'],
                    'classification': ErrorClassifications.explainedDiagnostic,
                    'explanation_id': explained['id'],
                    'basis':
                        'Audited explanation ${explained['id']}: process exited 0 after verified passing checks (${((explained['facts'] as Map)['supporting_checks'] as List).join(', ')}); terminal stream interruption stays recorded in raw history.',
                    'facts': explained['facts'],
                  }
                : null,
          ),
        );
    }
  }

  // One failing command can be reported twice: as the Bash failure and again as the subagent error it raised. Report it
  // once, on the Bash failure that carries the exit status, and keep the duplicate's event id as audit.
  final reported = <String, ErrorItem>{
    for (final x in items)
      if (x.category != 'subagent_error' &&
          '${x.evidence['target'] ?? ''}'.isNotEmpty)
        '${x.evidence['target']}': x,
  };
  items.removeWhere((x) {
    if (x.category != 'subagent_error') return false;
    final original = reported['${x.evidence['target'] ?? ''}'];
    if (original == null || '${x.evidence['target'] ?? ''}'.isEmpty) {
      return false;
    }
    (original.evidence['duplicate_reports'] ??= <String>[]);
    (original.evidence['duplicate_reports'] as List).add(x.eventId ?? x.title);
    return true;
  });

  for (final x in items) {
    final earlier = repeats[x.key];
    if (earlier != null) {
      x.evidence['earlier_failures_of_same_tests'] = earlier;
    }
  }

  // Execution-level problems recorded by the bridge itself.
  final auth = e.auth;
  final error = e.error == null ? null : redact(e.error!);
  if ((auth != null && auth['ok'] == false) ||
      (error?.contains('subscription-only policy') ?? false)) {
    items.add(
      ErrorItem(
        category: 'authentication_failure',
        classification: 'active_unresolved',
        title: 'Subscription-only authentication check failed',
        evidence: {'reason': auth?['reason'], 'error': error},
      ),
    );
  } else if (e.timedOut) {
    items.add(
      ErrorItem(
        category: 'timeout',
        classification: 'active_unresolved',
        title: 'Execution exceeded its ${e.deadlineMinutes}-minute limit',
        evidence: {'error': error},
      ),
    );
  } else if (e.interrupted) {
    items.add(
      ErrorItem(
        category: 'process_interruption',
        classification: 'active_unresolved',
        title: 'Claude Code process was interrupted',
        evidence: {'error': error},
      ),
    );
  } else if (e.state == ExecutionState.failed) {
    final streamExplained = finals.isNotEmpty
        ? explanationOfEvent(explanations, finals.last.id)
        : null;
    final isExplainedStreamInterruption =
        e.exitCode == 0 &&
        streamExplained?['kind'] == 'post_check_stream_interruption';
    items.add(
      ErrorItem(
        category: 'execution_failure',
        classification: isExplainedStreamInterruption
            ? ErrorClassifications.explainedDiagnostic
            : 'active_unresolved',
        title: 'Execution failed',
        evidence: {'error': error, 'exit_code': e.exitCode},
        resolution: isExplainedStreamInterruption
            ? {
                'event_id': streamExplained!['id'],
                'classification': ErrorClassifications.explainedDiagnostic,
                'explanation_id': streamExplained['id'],
                'basis':
                    'Audited explanation ${streamExplained['id']}: process exited 0 after verified passing checks; execution state remains failed as audit.',
                'facts': streamExplained['facts'],
              }
            : null,
      ),
    );
  }

  // Validators whose complete output was read from a retained file: each failed or unverifiable step is its own item.
  for (final c in checks.where(
    (c) => c['derived_from'] != null && c['status'] != 'passed',
  )) {
    final kind = c['kind'];
    final resolution = c['resolution'] as Map?;
    final failed = c['status'] == 'failed';
    items.add(
      ErrorItem(
        category: kind == 'test'
            ? 'test_failure'
            : kind == 'build'
            ? 'build_failure'
            : failed
            ? 'analyzer_error'
            : 'shell_command_failure',
        classification: resolution != null
            ? '${resolution['classification']}' == 'known_baseline'
                  ? 'known_baseline'
                  : 'corrected_and_verified'
            : failed
            ? 'active_unresolved'
            : 'unverified',
        title:
            '${kind == 'test'
                ? 'test'
                : kind == 'build'
                ? 'build'
                : 'check'} ${failed ? 'failed' : 'unverified'}: ${_clip('${c['command']}', 120)} (${c['step']}, ${c['derived_from']})',
        key: 'retained:${c['derived_from']}:${c['step']}',
        eventId: '${c['derived_from']}',
        evidence: {
          'step': c['step'],
          'target': c['command'],
          'exit_code': c['exit_code'],
          'basis': c['basis'],
          'retained_file': c['retained_file'],
          'retained_sha256': c['retained_sha256'],
          if (c['output_unavailable'] == true) 'output_unavailable': true,
          if (c['collision'] != null) 'collision': c['collision'],
        },
        resolution: resolution == null
            ? null
            : Map<String, Object?>.from(resolution),
      ),
    );
  }

  for (final line in _stderrErrors(e).take(10)) {
    items.add(
      ErrorItem(
        category: 'claude_stderr',
        classification: 'unverified',
        title: _clip(line, 160),
        evidence: {'source': 'claude_stderr.log'},
      ),
    );
  }

  // Report-level detail for failing test runs (names, not stack traces).
  if (project != null) {
    for (final item in items.where((x) => x.category == 'test_failure')) {
      final names = (item.evidence['baseline'] as Map?)?['new_failures'];
      if (names is List && names.isNotEmpty) {
        item.evidence['new_failures_vs_baseline'] = names.take(20).toList();
      }
    }
  }
  return ErrorReport(items, problemsDropped);
}

/// What kind of action the permission policy blocked. Matches command
/// invocations rather than substrings inside filenames or paths.
String denialKind(String command) {
  final c = command.toLowerCase();
  if (RegExp(
    r'(^|[;&|]\s*|\b(sudo|npx|dart\s+run|flutter)\s+)(firebase\s+deploy|supabase\s+(db\s+push|functions\s+deploy|secrets\s+set)|dart\s+pub\s+publish|flutter\s+pub\s+publish|npm\s+publish|terraform\s+apply|gh\s+release\s+create|fastlane\s+(deploy|release))\b',
  ).hasMatch(c)) {
    return 'production_or_publication';
  }
  // Whole words only: a file such as `token_ratios.json` or a flag such as
  // `--dart-define=SUPABASE_URL=…` is not a credential operation.
  if (RegExp(
    r'(^|[^a-z0-9_])(secrets?|credentials?|tokens?|api[_-]?keys?)($|[^a-z0-9_])|\.env\b',
  ).hasMatch(c)) {
    return 'credentials';
  }
  if (RegExp(r'git\s+(push|reset\s+--hard|clean)').hasMatch(c)) {
    return 'irreversible_git';
  }
  if (RegExp(
    r'\brm\s+-[a-z]*r|\bdrop\s+(table|schema)|truncate\b',
  ).hasMatch(c)) {
    return 'deletion';
  }
  if (RegExp(r'\bsudo\b').hasMatch(c)) return 'privileged';
  return 'other';
}

/// Denials that mean the work reached a step only the user may take.
bool denialNeedsUser(String command) => const {
  'production_or_publication',
  'credentials',
  'irreversible_git',
}.contains(denialKind(command));

/// A later call of the same tool on the same target that succeeded.
ReviewEvent? _laterSuccess(ReviewEvent failed, List<ReviewEvent> all) {
  if (failed.target == null) return null;
  for (final x in all) {
    if (x.seq <= failed.seq || x.kind != 'tool') continue;
    if (x.tool != failed.tool || x.target != failed.target) continue;
    if (x.status != 'ok') continue;
    if (x.tool == 'Bash' && x.exitCode != 0) continue;
    return x;
  }
  return null;
}

List<String> _stderrErrors(Execution e) {
  final f = File(e.stderrPath);
  if (!f.existsSync()) return const [];
  final len = f.lengthSync();
  final raf = f.openSync();
  try {
    final start = len > 6000 ? len - 6000 : 0;
    raf.setPositionSync(start);
    return utf8
        .decode(raf.readSync(len - start), allowMalformed: true)
        .split('\n')
        .where(_stderrError.hasMatch)
        .map(redact)
        .toList();
  } finally {
    raf.closeSync();
  }
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
