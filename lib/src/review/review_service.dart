import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import '../config.dart';
import '../errors.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../monitor/evidence_reconciliation.dart';
import '../monitor/monitor_results.dart';
import '../monitor/monitor_state.dart';
import '../projects/status.dart';
import '../security/paths.dart';
import '../security/redact.dart';
import '../testing/test_impact.dart';
import '../testing/test_ledger.dart';
import 'batch.dart';
import 'bridge_constants.dart';
import 'completion.dart';
import 'evidence_blockers.dart';
import 'successor_verification.dart';
import 'review_errors.dart';
import 'review_events.dart';
import 'recovery.dart';

const _maxIndexes = 4;
const maxEventsPerPage = 200;
const _eventsPageChars = 60000;
const reviewDiffPageChars = 40000;
const maxLinesPerRead = 400;
const _maxReadChars = 60000;
const _maxProjectFileBytes = 2 * 1024 * 1024;

/// Read-only evidence for ChatGPT's independent review of an execution.
/// Everything is derived from the bridge's own records (execution state,
/// the persisted Claude Code stream, task-scoped git snapshots, approved
/// test reports, STATUS.md); Claude Code's own statements are always
/// returned separately and labelled as claims.
class ReviewService {
  ReviewService(this.monitor, {this.completions, this.batches}) {
    // The Monitor reads the same current error items as the connector, so no surface drops an unresolved non-check error.
    monitor.currentErrorItems = (e) async => [for (final x in (await facts(e)).errors.items) x.toJson(brief: true)];
  }

  final MonitorService monitor;
  CompletionStore? completions;
  BatchStore? batches;
  final Map<String, ReviewEventIndex> _indexes = {};

  ExecutionManager get manager => monitor.manager;

  ProjectConfig project(Execution e) {
    final p = manager.config.project(e.projectId);
    if (p == null) {
      throw ToolError('Project ${e.projectId} is no longer configured.');
    }
    return p;
  }

  /// The execution's event index, caught up to the end of its stream.
  ReviewEventIndex index(Execution e) {
    var ix = _indexes.remove(e.id);
    if (ix == null) {
      final p = manager.config.project(e.projectId);
      ix = ReviewEventIndex(
        e,
        p?.path ?? '',
        p?.testCommandPatterns ?? const [],
      );
      if (_indexes.length >= _maxIndexes) {
        _indexes.remove(_indexes.keys.first);
      }
    }
    _indexes[e.id] = ix; // Most recently used last.
    ix.catchUp();
    return ix;
  }

  /// Verified checks, problems and counters (with approved test reports
  /// applied) plus the classified error report.
  Future<
    ({
      List<Map<String, Object?>> checks,
      List<Map<String, Object?>> problems,
      Map<String, Object?> counts,
      ErrorReport errors,
    })
  >
  facts(Execution e, {bool compare = true, List<Map<String, Object?>> successorCandidates = const []}) async {
    final t = monitor.tracker(e);
    final ev = await monitor.evidence(e, t, successorCandidates: successorCandidates);
    // Captured before any await: the bindings this very evidence was resolved with.
    final verdicts = monitor.successorVerdicts[e.id] ?? const <Map<String, Object?>>[];
    final classified = await classifyErrors(
      e: e,
      project: manager.config.project(e.projectId),
      checks: ev.checks,
      outstanding: t.metrics.outstandingFailures(ev.checks),
      problems: ev.problems,
      problemsDropped: t.metrics.problemsDropped,
      events: index(e),
    );
    final errors = withSuccessorVerifications(classified, verdicts);
    if (compare) await _markOrigins(e, errors);
    return (
      checks: ev.checks,
      problems: ev.problems,
      counts: ev.counts,
      errors: errors,
    );
  }

  /// The project's finished execution started just before [e], if any.
  Execution? previousOf(Execution e) => manager
      .recent(e.projectId, limit: 500)
      .where((x) => x.createdAt.isBefore(e.createdAt) && !isActive(x.state))
      .firstOrNull;

  /// Marks each active unresolved problem as `carried_over` (also
  /// unresolved, with the same subject, in the previous execution) or
  /// `new`, so newly introduced problems stand out.
  Future<void> _markOrigins(Execution e, ErrorReport errors) async {
    final open = errors.items.where(
      (x) => x.classification == 'active_unresolved',
    );
    if (open.isEmpty) return;
    final prev = previousOf(e);
    final before = prev == null
        ? const <String>{}
        : {
            for (final x in (await facts(prev, compare: false)).errors.items)
              if (x.classification == 'active_unresolved') x.key,
          };
    for (final x in open) {
      x.origin = before.contains(x.key) ? 'carried_over' : 'new';
    }
  }

  /// Records this execution's `bridge_test` runs in the project's reuse
  /// ledger (only results whose inputs still match the finished files) and
  /// checks every reuse claim of its plans. Runs in an isolate: hashing
  /// large test data must not stall the server.
  Future<Map<String, Object?>?> changeAwareTesting(Execution e) async {
    final p = manager.config.project(e.projectId);
    if (p == null) return null;
    if (!Directory(testRunsDir(e.dir)).existsSync() &&
        !Directory(testPlansDir(e.dir)).existsSync()) {
      return null;
    }
    final root = p.path, inputs = p.testReuseInputs, dir = e.dir, id = e.id;
    final ledger = ledgerPath(manager.config.stateDir, p.id);
    return Isolate.run(() {
      final impact = TestImpact(root, extraInputs: inputs);
      final store = TestLedger(ledger);
      final runs = store.ingest(
        executionId: id,
        executionDir: dir,
        impact: impact,
      );
      final fresh = <String>{
        for (final r in runs) ...(r['files'] as Map).keys.cast<String>(),
      };
      final reuse = TestLedger.verifyReuse(
        executionDir: dir,
        ledger: store.read(),
        impact: TestImpact(root, extraInputs: inputs),
        ranFresh: fresh,
      );
      return {
        'runs': [
          for (final r in runs)
            {
              'run': r['run'],
              'full_suite': r['full'],
              'exit_code': r['exit_code'],
              'started_at': r['started_at'],
              'finished_at': r['finished_at'],
              'provenance':
                  'executed during this task (bridge_test, JSON report parsed by the bridge)',
              'files': (r['files'] as Map).length,
              'passed': (r['files'] as Map).values.fold<int>(
                0,
                (a, x) => a + ((x as Map)['passed'] as int),
              ),
              'failed': (r['files'] as Map).values.fold<int>(
                0,
                (a, x) => a + ((x as Map)['failed'] as int),
              ),
              'skipped': (r['files'] as Map).values.fold<int>(
                0,
                (a, x) => a + ((x as Map)['skipped'] as int),
              ),
              'not_recorded_for_reuse': r['not_recorded'] ?? const [],
            },
        ],
        'reused': reuse,
        'note':
            'Reused results were not executed in this task: each is an '
            'earlier verified pass whose inputs are byte-identical.',
      };
    });
  }

  /// Compact facts stored in the completion record.
  Future<Map<String, Object?>> completionFacts(Execution e,{bool recordTesting=true,List<Map<String, Object?>> successorCandidates=const []}) async {
    final f = await facts(e,successorCandidates:successorCandidates);
    final changeAware = !recordTesting?null:await changeAwareTesting(e).catchError((Object err) {
      return <String, Object?>{'error': redact('$err')};
    });
    final changes = await monitor.files.changes(e);
    final ev = manager.readEvidence(e);
    var regressions = 0;
    for (final c in f.checks) {
      final b = (c['artifact'] as Map?)?['baseline'] as Map?;
      if (b?['verified'] == true) {
        regressions += ((b?['new_failures'] as List?) ?? const []).length;
      }
    }
    final denied = [
      for (final x in f.errors.items)
        if (x.category == 'permission_denial') '${x.evidence['target']}',
    ];
    final counts = f.errors.counts();
    final result = <String, Object?>{
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel:
          e.reportedModel ??
          (ev?[BridgeKeys.reportedModel] as String?) ??
          AgentIds.unverifiedModel,
      BridgeKeys.effort: e.effort,
      'verification': {
        'evidence_finalized': ev != null,
        'subscription_verified': authSummary(
          e,
          monitor.tracker(e).metrics.apiKeySource,
        )['subscription_verified'],
        'checks_passed': f.counts['checks_passed'],
        'checks_failed': f.counts['checks_failed'],
        'checks_command_error':f.counts['checks_command_error'],
        'checks_unknown': f.counts['checks_unknown'],
        // A failed gate stays failed (`checks_failed`); only a failure the Bridge verified against an exact baseline of failing
        // test identities (`inherited_checks_failed`, no new failure among them) is not an unresolved defect of this run.
        'unresolved_checks_failed':f.checks.where((c)=>const ['failed','command_error'].contains(c['status'])&&c['resolution']==null&&!_inheritedVerified(c)).length,
        'inherited_checks_failed':f.checks.where((c)=>const ['failed','command_error'].contains(c['status'])&&((c['resolution'] as Map?)?['classification']=='known_baseline'||(c['resolution']==null&&_inheritedVerified(c)))).length,
        'unresolved_checks_unknown':f.checks.where((c)=>c['status']=='unknown'&&c['resolution']==null).length,        ...(){final blockers=evidenceBlockers(f.checks,f.errors);return blockers.isEmpty?const <String,Object?>{}:{'blockers':blockers};}(),
        'diagnostic_resolutions':[for(final item in f.errors.items)if(item.classification=='explained_diagnostic')item.toJson()],
        'check_resolutions':[for(final c in f.checks)if(c['resolution']!=null){'event_id':c['step']==null?'ev_${c['seq']}':'ev_${c['seq']}/${c['step']}','original_status':c['status'],'resolution':c['resolution']}],
      },
      'changed_files': changes['available'] == true
          ? (changes['files'] as List).length
          : null,
      'errors': counts,
      'error_count': counts['active_unresolved']! + counts['unverified']!,
      'unresolved_new': f.errors.items.where((x) => x.origin == 'new').length,
      'unresolved_carried_over': f.errors.items
          .where((x) => x.origin == 'carried_over')
          .length,
      'denials_needing_user': f.errors.items
          .where((x) => x.evidence['needs_user'] == true)
          .length,
      'new_regressions': regressions,
      'denied_commands': denied.take(20).toList(),
      'unresolved_items': _unresolved(f.errors),
      'change_scope': changes['available'] == true
          ? changeScope([
              for (final x in (changes['files'] as List).cast<Map>())
                '${x['path']}',
            ])
          : null,
      'change_aware_testing': ?changeAware,
      'checkpoints': readCheckpoints(e.dir),
      'evidence_refs': {
        'files': ['claude_stream.jsonl', 'evidence.json', 'changes.diff'],
        'mcp_tools': [
          'get_execution_summary',
          'get_review_evidence',
          'get_error_report',
          'get_test_evidence',
          'get_code_changes',
        ],
      },
    };
    // How it ended and whether a corrective cycle can continue it.
    result['recovery'] = classifyRecovery(e, result);
    return result;
  }

  /// Active unresolved and unverified problems (key and short title): the
  /// failure signature corrective cycles are measured against.
  static List<Map<String, Object?>> _unresolved(ErrorReport errors) => [
    for (final x in errors.items.where(
      (x) =>
          x.classification == 'active_unresolved' ||
          x.classification == 'unverified',
    ))
      {
        'key': x.key,
        'title': x.title.length > 200
            ? '${x.title.substring(0, 200)}…'
            : x.title,
        'category': x.category,
        'origin': ?x.origin,
      },
  ].take(20).toList();

  /// What a continuation of [e] inherits: its unresolved problems and the
  /// commands the permission policy denied (from the verified evidence;
  /// older completion records did not store the problems).
  Future<Map<String, Object?>> continuationEvidence(Execution e) async {
    final record = completions?.read(e) ?? const {};
    var items = record['unresolved_items'];
    if (items == null) {
      try {
        items = _unresolved((await facts(e)).errors);
      } catch (err) {
        items = [
          {
            'key': 'unavailable',
            'title': 'Problems unavailable: ${redact('$err')}',
          },
        ];
      }
    }
    return {
      'unresolved_items': items,
      'denied_commands': record['denied_commands'] ?? const [],
      'denials_needing_user': record['denials_needing_user'] ?? 0,
    };
  }

  /// Compact digest for the dashboard's review panel.
  Future<Map<String, Object?>> dashboardDigest(Execution e) async {
    final f = await facts(e);
    return {
      'errors': f.errors.counts(),
      'open_items': [
        for (final x in f.errors.items.where(
          (x) =>
              x.classification == 'active_unresolved' ||
              x.classification == 'known_baseline',
        ))
          x.toJson(brief: true),
      ].take(15).toList(),
      'failing_runs': [
        for (final c in f.checks.where((c) => c['status'] == 'failed'))
          {
            'seq': c['seq'],
            'command': _clip('${c['command']}', 160),
            'failed': c['failed'],
            'failing_tests':
                ((c['artifact'] as Map?)?['failing_tests'] as List?)
                    ?.take(10)
                    .toList(),
          },
      ].take(10).toList(),
    };
  }

  /// The public completion-event payload: identifiers, outcome and counts
  /// only. No file names, paths, logs, prompts or source text, because it
  /// leaves the Mac (for example as a GitHub pull request).
  Future<Map<String, Object?>> completionPayload(
    Execution e,
    String eventId,
    String automationState,
  ) async {
    final r = completions?.read(e) ?? await completionFacts(e);
    final errors = (r['errors'] as Map?) ?? const {};
    final v = (r['verification'] as Map?) ?? const {};
    final sf =
        ((manager.readEvidence(e) ?? const {})['status_file'] as Map?) ??
        const {};
    final unresolved = (errors['active_unresolved'] as int?) ?? 0;
    final needs = humanIntervention(e, r, automationState);
    return {
      'schema': 1,
      'event_id': eventId,
      if (eventId.startsWith('evt-test-')) 'test': true,
      'project_id': e.projectId,
      'execution_id': e.id,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel:
          e.reportedModel ?? AgentIds.unverifiedModel,
      'outcome': e.lifecycle,
      'exit_code': e.exitCode,
      'finished_at': e.finishedAt?.toIso8601String(),
      'evidence': {
        'finalized': v['evidence_finalized'] ?? false,
        'basis': completionSnapshotBasis,
        'changed_files': r['changed_files'],
        'checks_passed': v['checks_passed'],
        'checks_failed': v['checks_failed'],
        'checks_unknown': v['checks_unknown'],
        'unresolved_errors': unresolved,
        'unresolved_new': r['unresolved_new'] ?? 0,
        'unverified_errors': errors['unverified'] ?? 0,
        'permission_denials':
            ((r['denied_commands'] as List?) ?? const []).length,
        'status_md_changed': sf['changed'] == true,
      },
      'needs_user': needs.isNotEmpty,
      'automation_state': automationState,
      'mcp': {'tool': 'get_completion_event', 'event_id': eventId},
    };
  }

  /// Reasons the user must step in (generic phrases, no paths or commands).
  static List<String> humanIntervention(
    Execution e,
    Map<String, Object?> record,
    String automationState,
  ) {
    final errors = (record['errors'] as Map?) ?? const {};
    // Correctable engineering failures (timeouts, failing tests, analyzer
    // or application errors) go to a corrective cycle, not to the user.
    final recoverable = (record['recovery'] as Map?)?['recoverable'] == true;
    return [
      if (automationState != 'enabled') 'automation is $automationState',
      if (e.state == ExecutionState.failed && !recoverable)
        'the execution failed',
      if (e.state == ExecutionState.cancelled) 'the execution was cancelled',
      if (((record['denials_needing_user'] as int?) ?? 0) > 0)
        'a production, credential or irreversible step was denied and needs the user',
      if (((errors['active_unresolved'] as int?) ?? 0) > 0 && !recoverable)
        '${errors['active_unresolved']} unresolved error(s)',
      if ((record['verification'] as Map?)?['evidence_finalized'] != true)
        'evidence was not finalized',
    ];
  }

  // ---------------------------------------------------------------- summary

  Future<Map<String, Object?>> summary(Execution e) async {
    final p = project(e);
    final f = await facts(e);
    final changes = await monitor.files.changes(e);
    final ev = manager.readEvidence(e) ?? const <String, Object?>{};
    final claude = (ev['claude'] as Map?) ?? const {};
    final sf = (ev['status_file'] as Map?) ?? const {};
    final status = StatusSnapshot.read(p);
    final headline = status.exists
        ? describeStatus(status)['latest_entry_headline']
        : null;
    final files = (changes['files'] as List?)?.cast<Map>() ?? const [];
    List<String> named(String change) => [
      for (final x in files)
        if (x['change'] == change) '${x['path']}',
    ];
    final tests = [
      for (final c in f.checks)
        {
          'event_id': 'ev_${c['seq']}',
          'kind': c['kind'],
          'command': _clip('${c['command']}', 200),
          'status': c['status'],
          'passed': ?c['passed'],
          'failed': ?c['failed'],
          'skipped': ?c['skipped'],
          'exit_code': ?c['exit_code'],
        },
    ];
    final finalText = claude['final_response'] as String?;
    return {
      'project': p.id,
      'project_name': p.name,
      'execution_id': e.id,
      'state': e.lifecycle,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel:
          e.reportedModel ??
          (ev[BridgeKeys.reportedModel] as String?) ??
          AgentIds.unverifiedModel,
      BridgeKeys.effort: e.effort,
      'created_at': e.createdAt.toIso8601String(),
      'started_at': e.startedAt?.toIso8601String(),
      'finished_at': e.finishedAt?.toIso8601String(),
      'duration_seconds': e.duration?.inSeconds,
      'bridge_verified': {
        'note':
            'Facts the bridge established itself from its execution record, '
            'task-scoped git snapshots, the persisted Claude Code event '
            'stream and approved test reports.',
        'authentication': authSummary(
          e,
          monitor.tracker(e).metrics.apiKeySource,
        ),
        'process_exit_code': e.exitCode,
        'result': claude['result_subtype'],
        'finalized': !isActive(e.state) && ev.isNotEmpty,
        'error': e.error == null ? null : redact(e.error!),
        'changes': changes['available'] == true
            ? {
                'changed_files': files.length,
                'created': _cap(named('created'), 40),
                'modified': _cap(named('modified'), 40),
                'deleted': _cap(named('deleted'), 40),
                if (changes['live'] == true) 'live': true,
              }
            : {'available': false, 'reason': changes['reason']},
        'tests_and_checks': {
          'verified_passed': f.counts['checks_passed'],
          'verified_failed': f.counts['checks_failed'],
          'unknown_outcome': f.counts['checks_unknown'],
          'runs': _cap(tests, 15),
        },
        'errors': f.errors.counts(),
        'permission_denials': f.counts['permission_denials'],
        'status_md': {
          'path': p.statusFile,
          'changed_by_task': sf['changed'],
          'latest_headline': headline,
        },
        'remaining_known_issues': [
          for (final x in f.errors.items.where(
            (x) => x.classification == 'active_unresolved',
          ))
            x.title,
        ].take(10).toList(),
      },
      'claude_claims': {
        'note':
            '${agentDisplayName(e.agent)}\'s own final report. Not verified by the bridge; '
            'compare it with the evidence above.',
        'final_response': finalText == null
            ? null
            : _clip(redact(finalText), 1500),
        'final_response_chars': finalText?.length,
      },
      'review': completions?.reviewOf(e),
      'completion': completions?.read(e)?['notification'],
      if (batches?.active(p.id) != null)
        'batch': batches!.describe(batches!.active(p.id)!),
      'details': {
        'events': 'get_execution_events',
        'changes': 'get_code_changes',
        'tests': 'get_test_evidence',
        'errors': 'get_error_report',
        'review_evidence': 'get_review_evidence',
        'source': 'get_project_file',
      },
    };
  }

  // ----------------------------------------------------------------- events

  Map<String, Object?> events(
    Execution e, {
    int? afterSeq,
    List<String>? types,
    String? minSeverity,
    DateTime? since,
    DateTime? until,
    int limit = 50,
    bool latest = false,
    bool includeOutput = true,
  }) {
    for (final t in types ?? const <String>[]) {
      if (!reviewEventTypes.contains(t)) {
        throw ToolError(
          'Unknown event type "$t". Use: ${reviewEventTypes.join(', ')}.',
        );
      }
    }
    const order = ['info', 'warning', 'error'];
    if (minSeverity != null && !order.contains(minSeverity)) {
      throw ToolError('"min_severity" must be info, warning or error.');
    }
    final ix = index(e);
    final all = [
      ..._lifecycleEvents(e, ix, first: true),
      ...ix.events,
      ..._lifecycleEvents(e, ix, first: false),
    ];
    bool matches(ReviewEvent x) {
      if (afterSeq != null && x.seq <= afterSeq) return false;
      if (types != null && types.isNotEmpty && !x.types.any(types.contains)) {
        return false;
      }
      if (minSeverity != null &&
          order.indexOf(x.severity) < order.indexOf(minSeverity)) {
        return false;
      }
      if (since != null || until != null) {
        final ts = DateTime.tryParse(x.ts ?? '');
        if (ts == null) return false;
        if (since != null && ts.isBefore(since)) return false;
        if (until != null && ts.isAfter(until)) return false;
      }
      return true;
    }

    final hits = all.where(matches).toList();
    final n = limit.clamp(1, maxEventsPerPage);
    final window = latest && hits.length > n
        ? hits.sublist(hits.length - n)
        : hits;
    final page = <Map<String, Object?>>[];
    var chars = 0;
    for (final x in window) {
      final j = x.toJson(outputLimit: includeOutput ? 1500 : 0);
      if (!includeOutput) j.remove('output');
      chars += j.toString().length;
      if (page.length >= n || (page.isNotEmpty && chars > _eventsPageChars)) {
        break;
      }
      page.add(j);
    }
    final lastSeq = page.isEmpty ? afterSeq : page.last['seq'] as int;
    final more = !latest && page.length < hits.length;
    return {
      'execution_id': e.id,
      'state': e.lifecycle,
      'total_matching': hits.length,
      'returned': page.length,
      'events': page,
      'next_after_seq': more ? lastSeq : null,
      'cursor_note': more
          ? 'Call again with after_seq=$lastSeq for the next page.'
          : (isActive(e.state)
                ? 'No more events yet; the execution is still running. '
                      'Call again later with after_seq=${lastSeq ?? 0}.'
                : 'This is the end of the event log.'),
    };
  }

  /// Bridge lifecycle markers around the Claude Code events: launch (seq 0)
  /// and, once finished, finalization (after the last stream line).
  List<ReviewEvent> _lifecycleEvents(
    Execution e,
    ReviewEventIndex ix, {
    required bool first,
  }) {
    if (first) {
      if (e.startedAt == null) return const [];
      return [
        ReviewEvent(0, 'lifecycle', 'Bridge launched ${agentDisplayName(e.agent)}')
          ..ts = e.startedAt!.toIso8601String()
          ..status = 'ok'
          ..output = e.auth == null
              ? null
              : 'Subscription check: ${e.auth!['ok'] == true ? 'passed' : 'failed'}'
                    ' (${e.auth!['reason'] ?? e.auth!['method'] ?? ''})',
      ];
    }
    if (isActive(e.state)) return const [];
    return [
      ReviewEvent(
          (ix.lines + 1) * 100,
          'lifecycle',
          'Bridge finalized the execution: ${e.lifecycle}',
        )
        ..ts = e.finishedAt?.toIso8601String()
        ..status = e.state == ExecutionState.completed ? 'ok' : 'error'
        ..exitCode = e.exitCode
        ..output = e.error == null ? null : redact(e.error!),
    ];
  }

  Map<String, Object?> event(Execution e, String id, {int offset = 0}) {
    final seq = int.tryParse(id.replaceFirst('ev_', ''));
    final ix = index(e);
    final ev = ix.events.where((x) => x.seq == seq).firstOrNull;
    if (ev == null) {
      throw ToolError('Unknown event "$id" in ${e.id}.');
    }
    return {
      'execution_id': e.id,
      'event': ev.toJson(outputLimit: 0)..remove('output'),
      'full_output':
          ix.fullOutput(ev, offset, _maxReadChars) ??
          {
            'note': ev.tool == 'Read'
                ? 'File contents read by ${agentDisplayName(e.agent)} are not repeated here; '
                      'use get_project_file.'
                : 'No separately stored output for this event.',
            'text': ev.output,
          },
    };
  }

  // ---------------------------------------------------------------- changes

  Future<
    ({String before, String after, List<Map<String, Object?>> files, bool live})
  >
  _snapshot(Execution e) async {
    final s = await monitor.files.snapshot(e);
    if (s == null) {
      throw ToolError(
        'No task-scoped snapshots for ${e.id} (not a git repository, or the '
        'task never started).',
      );
    }
    return s;
  }

  Future<Map<String, Object?>> changeList(
    Execution e, {
    List<String>? prefixes,
    String? change,
  }) async {
    final s = await _snapshot(e);
    final files = s.files.where((f) {
      if (change != null && f['change'] != change) return false;
      if (prefixes != null && prefixes.isNotEmpty) {
        return prefixes.any((x) => '${f['path']}'.startsWith(x));
      }
      return true;
    }).toList();
    final groups = <String, Map<String, int>>{};
    for (final f in files) {
      final path = '${f['path']}';
      final top = path.contains('/') ? '${path.split('/').first}/' : path;
      final g = groups.putIfAbsent(
        top,
        () => {'files': 0, 'added': 0, 'deleted': 0},
      );
      g['files'] = g['files']! + 1;
      g['added'] = g['added']! + ((f['added'] as int?) ?? 0);
      g['deleted'] = g['deleted']! + ((f['deleted'] as int?) ?? 0);
    }
    return {
      'execution_id': e.id,
      'scope':
          'Only this task\'s changes: the bridge compares its own working-tree '
          'snapshot taken at launch with ${s.live ? 'a live snapshot (task still running)' : 'the snapshot taken at completion'}. '
          'Pre-existing uncommitted changes are excluded.',
      'live': s.live,
      'total_files': files.length,
      'groups': groups,
      'files': [
        for (final f in files)
          {
            ...f,
            if (looksSecret('${f['path']}'))
              'note':
                  'Looks like a credentials file; content is never returned.',
          },
      ],
    };
  }

  /// Task-scoped diff of [paths] (each must be a file this task changed),
  /// paged by character offset.
  Future<Map<String, Object?>> diff(
    Execution e,
    List<String> paths, {
    int offset = 0,
  }) async {
    final s = await _snapshot(e);
    final changed = {for (final f in s.files) '${f['path']}'};
    for (final path in paths) {
      if (!changed.contains(path)) {
        throw ToolError(
          '"$path" was not changed by ${e.id}. Use get_project_file to read '
          'unchanged files.',
        );
      }
      if (looksSecret(path)) {
        throw ToolError(
          '"$path" looks like a credentials file; its diff is never returned.',
        );
      }
    }
    final git = manager.gitFor(project(e));
    final text = redact(
      await git.diffTrees(s.before, s.after, [
        '--no-color',
        '--no-renames',
        '--',
        ...paths,
      ]),
    );
    final start = offset.clamp(0, text.length);
    final end = (start + reviewDiffPageChars).clamp(0, text.length);
    return {
      'execution_id': e.id,
      'paths': paths,
      'live': s.live,
      'total_chars': text.length,
      'offset': start,
      'next_offset': end < text.length ? end : null,
      'diff': text.substring(start, end),
    };
  }

  /// Content of a changed file before or after the task, optionally limited
  /// to a line range or the declaration of [symbol].
  Future<Map<String, Object?>> changedFileContent(
    Execution e,
    String path, {
    required String version,
    int? startLine,
    int? endLine,
    String? symbol,
  }) async {
    final s = await _snapshot(e);
    final f = s.files.where((x) => x['path'] == path).firstOrNull;
    if (f == null) {
      throw ToolError(
        '"$path" was not changed by ${e.id}. Use get_project_file for other files.',
      );
    }
    if (looksSecret(path)) {
      throw ToolError(
        '"$path" looks like a credentials file and is never returned.',
      );
    }
    if (version != 'before' && version != 'after') {
      throw ToolError('"version" must be "before" or "after".');
    }
    final text = await manager
        .gitFor(project(e))
        .fileAt(version == 'before' ? s.before : s.after, path);
    if (text == null) {
      return {
        'execution_id': e.id,
        'path': path,
        'version': version,
        'exists': false,
        'note': version == 'before'
            ? 'The file did not exist before this task.'
            : 'The file was deleted by this task.',
      };
    }
    return {
      'execution_id': e.id,
      'version': version,
      'change': f['change'],
      ...textSlice(
        path,
        text,
        startLine: startLine,
        endLine: endLine,
        symbol: symbol,
      ),
    };
  }

  // ------------------------------------------------------------ project file

  /// Read-only, bounded access to one file (or directory listing) inside a
  /// configured project. Credentials, git internals, git-ignored files,
  /// binaries and anything resolving outside the project are refused.
  Future<Map<String, Object?>> projectFile(
    ProjectConfig p,
    String path, {
    int? startLine,
    int? endLine,
    String? symbol,
    String? find,
  }) async {
    final rel = path.trim().replaceFirst(RegExp(r'^\./'), '');
    final String real;
    try {
      real = rel.isEmpty || rel == '.' ? p.path : resolveInside(p.path, rel);
    } on PathDeniedException catch (err) {
      throw ToolError(err.message);
    }
    final canonicalRel = real == p.path
        ? ''
        : real.substring(p.path.length + 1);
    if (canonicalRel.isNotEmpty && looksSecret(canonicalRel)) {
      throw ToolError(
        '"$rel" resolves to a credentials-like file and is never read.',
      );
    }
    final type = FileSystemEntity.typeSync(real);
    if (type == FileSystemEntityType.notFound) {
      throw ToolError('"$rel" does not exist in ${p.id}.');
    }
    if (canonicalRel.isNotEmpty && await _ignored(p, canonicalRel)) {
      throw ToolError(
        '"$rel" is ignored by git (local or generated files are not exposed).',
      );
    }
    if (type == FileSystemEntityType.directory) {
      final entries = <Map<String, Object?>>[];
      final children = Directory(real).listSync(followLinks: false)
        ..sort((a, b) => a.path.compareTo(b.path));
      String relOf(FileSystemEntity c) {
        final name = c.path.substring(real.length + 1);
        return canonicalRel.isEmpty ? name : '$canonicalRel/$name';
      }

      final ignored = await _ignoredSet(p, children.map(relOf).toList());
      for (final c in children) {
        final name = c.path.substring(real.length + 1);
        final childRel = relOf(c);
        if (name == '.git' ||
            ignored.contains(childRel) ||
            looksSecret(childRel) ||
            looksSecret('$childRel/')) {
          continue;
        }
        entries.add({
          'name': name,
          'type': c is Directory ? 'directory' : 'file',
        });
        if (entries.length >= 300) break;
      }
      return {
        'project': p.id,
        'path': canonicalRel.isEmpty ? '.' : canonicalRel,
        'type': 'directory',
        'entries': entries,
        'note': 'Credentials-like, git-ignored and .git entries are omitted.',
      };
    }
    final file = File(real);
    final size = file.lengthSync();
    if (size > _maxProjectFileBytes) {
      throw ToolError(
        '"$rel" is ${size ~/ 1024} KB; only files up to 2 MB are readable.',
      );
    }
    final bytes = file.readAsBytesSync();
    if (bytes.take(8000).contains(0)) {
      throw ToolError('"$rel" is a binary file.');
    }
    final decoded = utf8.decode(bytes, allowMalformed: true);
    if (find != null && find.isNotEmpty) {
      final lines = decoded.split('\n');
      final hits = <Map<String, Object?>>[];
      for (var i = 0; i < lines.length && hits.length < 50; i++) {
        if (lines[i].contains(find)) {
          hits.add({
            'line': i + 1,
            'text': _clip(redact(lines[i].trim()), 240),
          });
        }
      }
      return {
        'project': p.id,
        'path': canonicalRel,
        'find': find,
        'matches': hits,
        'line_count': lines.length,
      };
    }
    return {
      'project': p.id,
      ...textSlice(
        canonicalRel,
        decoded,
        startLine: startLine,
        endLine: endLine,
        symbol: symbol,
      ),
    };
  }

  /// The subset of [paths] git ignores (one `check-ignore --stdin` call).
  Future<Set<String>> _ignoredSet(ProjectConfig p, List<String> paths) async {
    if (paths.isEmpty) return const {};
    final git = await Process.start(
      'git',
      ['check-ignore', '--stdin'],
      workingDirectory: p.path,
      environment: {'GIT_OPTIONAL_LOCKS': '0'},
    );
    git.stdin.write(paths.join('\n'));
    await git.stdin.close();
    final out = await git.stdout.transform(utf8.decoder).join();
    unawaited(git.stderr.drain<void>());
    await git.exitCode;
    return out.split('\n').where((l) => l.isNotEmpty).toSet();
  }

  Future<bool> _ignored(ProjectConfig p, String rel) async {
    final r = await manager.gitFor(p).run(['check-ignore', '-q', '--', rel]);
    return r.exitCode == 0;
  }

  // ------------------------------------------------------------------ tests

  Future<Map<String, Object?>> testEvidence(
    Execution e, {
    String? kind,
    String? status,
    String? eventId,
  }) async {
    final p = project(e);
    final f = await facts(e);
    final ev = manager.readEvidence(e) ?? const <String, Object?>{};
    if (eventId != null) {
      final c = f.checks.where((c) => 'ev_${c['seq']}' == eventId).firstOrNull;
      if (c == null) {
        throw ToolError('No test or check run "$eventId" in ${e.id}.');
      }
      final failures = await monitor.artifacts.failures(
        '${c['command']}',
        e,
        p,
      );
      final call = index(e).events.where((x) => x.seq == c['seq']).firstOrNull;
      return {
        'execution_id': e.id,
        'run': _check(c),
        if(c['kind']=='domain_integrity')'related_domain_checks':[for(final other in f.checks)if(other['kind']=='domain_integrity'&&other['seq']==c['seq'])_check(other)],
        'failures_from_report': failures,
        'output_tail': call?.output,
        'full_output': call == null
            ? null
            : 'get_execution_events with event_id="${call.id}"',
      };
    }
    final runs = [
      for (final c in f.checks)
        if ((kind == null || c['kind'] == kind) &&
            (status == null || c['status'] == status))
          _check(c),
    ];
    final verify = (ev['bridge_verify_commands'] as List?) ?? const [];
    return {
      'execution_id': e.id,
      'state': e.lifecycle,
      'how_to_read':
          'status passed/failed is verified from the tool\'s own output '
          '(summary line, JSON report, analyzer verdict) or the exit status '
          'of a plain, unwrapped command. A pipeline that exited 0 is never '
          'counted as a pass. unknown = no trustworthy evidence; '
          'command_error = the shell command failed but no test verdict '
          'exists. Domain integrity checks are separately identified; no unit tests or project validators are executed to answer this request.',
      'counts': {
        'runs': runs.length,
        'unit_test_runs':runs.where((r)=>r['kind']=='test').length,
        'domain_checks_passed':runs.where((r)=>r['kind']=='domain_integrity'&&r['status']=='passed').length,
        'passed': runs.where((r) => r['status'] == 'passed').length,
        'failed': runs.where((r) => r['status'] == 'failed').length,
        'unknown': runs.where((r) => r['status'] == 'unknown').length,
        'command_error': runs
            .where((r) => r['status'] == 'command_error')
            .length,
        'cancelled': runs.where((r) => r['status'] == 'cancelled').length,
      },
      // The same classification the Monitor shows: current, verified-baseline, corrected and unknown, with the review.
      'evidence_reconciliation': reconcileEvidence(f.checks, review: completions?.reviewOf(e), errors: [for (final x in f.errors.items) x.toJson(brief: true)]),
      'runs': _cap(runs, 60),
      'outstanding_failures': [
        for (final o in f.errors.items.where(
          (x) => x.classification == 'active_unresolved' && x.eventId != null,
        ))
          o.eventId,
      ],
      'change_aware_testing':
          completions?.read(e)?['change_aware_testing'] ??
          (TestLedger.readRuns(e.dir, p.path).isEmpty
              ? null
              : {
                  'runs_so_far': TestLedger.readRuns(e.dir, p.path).length,
                  'note':
                      'Reuse claims are verified when the execution finishes.',
                }),
      'bridge_verify_commands': [
        for (final v in verify.cast<Map>())
          {...v, 'provenance': 'executed by the bridge after the task'},
      ],
      'not_run': [
        if (!f.checks.any((c) => c['kind'] == 'test'))
          'No unit-test command was observed in this execution. Domain integrity checks, if present, are separate.',
        if (!f.checks.any((c) => c['kind'] == 'validate'))
          'No analyze or format check was observed in this execution.',
        if (p.verifyCommands.isEmpty)
          'No bridge verification commands are configured, so the bridge '
              'did not re-run tests itself.',
      ],
    };
  }

  static Map<String, Object?> _check(Map<String, Object?> c) {
    final a = c['artifact'] as Map?;
    return {
      'event_id': 'ev_${c['seq']}',
      'kind': c['kind'],
      'command': _clip('${c['command']}', 600),
      'subagent': ?c['agent'],
      if(c['kind']=='domain_integrity')'check_id':c['id'],
      if(c['kind']=='domain_integrity')...{for(final k in ['execution_id','validator','observed_at','recognized_at','observed_result','artifact_binding','scope','observation_resolutions'])k:c[k]},
      'provenance': c['kind']=='domain_integrity'?c['provenance']:a != null && a['status'] == 'stale'
          ? 'executed during this task; the report it names was NOT written '
                'during this task (reused/stale), so it was not counted'
          : c['retained_file'] != null
          ? 'executed during this task; complete output and exit status read by the Bridge from the retained files ${c['retained_file']}${c['retained_exit_file'] == null ? '' : ' and ${c['retained_exit_file']}'}'
          : 'executed during this task (observed in the agent event stream)',
      // A check read from a retained output file (a wrapper's `<label>.out`): its label and files.
      'step': ?c['step'],
      'retained_file': ?c['retained_file'],
      'retained_exit_file': ?c['retained_exit_file'],
      'wrong_command': ?c['wrong_command'],
      'exit_code': c['exit_code'],
      'status': c['status'],
      'basis': c['basis'],
      'passed': ?c['passed'],
      'failed': ?c['failed'],
      'skipped': ?c['skipped'],
      'issues': ?c['issues'],
      'errors': ?c['errors'],
      // The runner's own per-file results: what this run covered.
      'files': ?c['files'],
      'duration_ms': ?c['dur_ms'],
      if (a != null)
        'report': {
          'path': a['path'],
          'status': a['status'],
          'note': ?a['note'],
          'modified_at': ?a['modified_at'],
          'failing_tests': ?(a['failing_tests'] as List?)?.take(30).toList(),
          'failing_names_captured': ?a['failing_names_captured'],
          'baseline': ?a['baseline'],
        },
    };
  }

  // ----------------------------------------------------------------- errors

  Future<Map<String, Object?>> errorReport(
    Execution e, {
    String? classification,
    String? category,
  }) async {
    final f = await facts(e);
    final items = f.errors.items.where(
      (x) =>
          (classification == null || x.classification == classification) &&
          (category == null || x.category == category),
    );
    return {
      'execution_id': e.id,
      'state': e.lifecycle,
      // The one current reading of the evidence, identical to the Monitor's and to get_test_evidence.
      'evidence_reconciliation': reconcileEvidence(f.checks, review: completions?.reviewOf(e), errors: [for (final x in f.errors.items) x.toJson(brief: true)]),
      'classifications': {
        'active_unresolved':
            'Verified failure or execution problem with no later verified fix.',
        'corrected_and_verified':
            'A later run verified by the bridge supersedes it (see resolution).',
        'expected_safety_restriction':
            'Blocked by the permission policy (denied by design).',
        'known_baseline':
            'An audited explanation bound the failure to retained baseline evidence (identical failing tests and error texts). A configured name list alone never qualifies.',
        'unverified':
            'Failed, but nothing verifies whether it mattered or was fixed '
            '(e.g. grep exiting 1, a tool error with no identical retry).',
      },
      'counts': f.errors.counts(),
      'by_category': f.errors.categoryCounts(),
      if (f.errors.dropped > 0)
        'note':
            '${f.errors.dropped} older problems were dropped from the bounded '
            'in-memory list; counts above include only those retained.',
      'errors': _cap([for (final x in items) x.toJson()], 80),
    };
  }

  // ------------------------------------------------------- review evidence

  /// Evidence answering the standard review questions. The bridge reports
  /// what it can establish; it never issues an architectural verdict or an
  /// approval.
  Future<Map<String, Object?>> reviewEvidence(Execution e) async {
    final p = project(e);
    final f = await facts(e);
    final t = monitor.tracker(e);
    final results = await finalResults(
      e: e,
      t: t,
      manager: manager,
      files: monitor.files,
      checks: f.checks,
      problems: f.problems,
    );
    final changes = (results['changes'] as Map?) ?? const {};
    final files = ((changes['files'] as List?) ?? const []).cast<Map>();
    String role(String path) {
      if (RegExp(
        r'(^|/)(test|integration_test|tests?)/|_test\.\w+$',
      ).hasMatch(path)) {
        return 'test';
      }
      if (RegExp(r'\.(md|txt|rst)$', caseSensitive: false).hasMatch(path)) {
        return 'documentation';
      }
      if (RegExp(
        r'(^|/)(lib|src|bin|app|supabase|server|tool)/',
      ).hasMatch(path)) {
        return 'implementation';
      }
      return 'other';
    }

    final implementation = [
      for (final x in files)
        if (role('${x['path']}') == 'implementation') x,
    ];
    final testRuns = f.checks.where((c) => c['kind'] == 'test').toList();
    final testedFiles = <String>{
      for (final c in testRuns)
        ...RegExp(
          r'[\w./-]*_test\.dart',
        ).allMatches('${c['command']}').map((m) => m[0]!),
    };
    final wholeSuiteRan = testRuns.any(
      (c) => !RegExp(r'_test\.dart|test/\S').hasMatch('${c['command']}'),
    );
    final untested = [
      for (final x in implementation)
        if ('${x['path']}'.endsWith('.dart') &&
            !wholeSuiteRan &&
            !testedFiles.any(
              (t) => t.contains(
                '${x['path']}'
                    .split('/')
                    .last
                    .replaceFirst('.dart', '_test.dart'),
              ),
            ))
          x['path'],
    ];
    final watch = [
      for (final w in p.reviewWatchPaths)
        {
          'label': w.label,
          'changed_files': [
            for (final x in files)
              if (w.pattern.hasMatch('${x['path']}')) x['path'],
          ],
        },
    ];
    final status = (results['status_md'] as Map?) ?? const {};
    final verifiedNumbers = {
      for (final c in testRuns.where((c) => c['passed'] != null))
        'ev_${c['seq']}': '${c['passed']} passed, ${c['failed'] ?? 0} failed',
    };
    final claimed =
        RegExp(
              r'(\d[\d,]*)\s+(passed|failed|passing|failing)',
              caseSensitive: false,
            )
            .allMatches(
              '${status['text'] ?? ''}'.split('\n').take(60).join('\n'),
            )
            .map((m) => m[0])
            .toSet()
            .take(12)
            .toList();
    final errors = f.errors;
    final blockers = <String>[
      if (isActive(e.state)) 'The execution is still ${e.lifecycle}.',
      if (!isActive(e.state) &&
          (results['outcome'] as Map)['finalized'] != true)
        'The bridge did not finalize evidence for this execution.',
      if (authSummary(e, t.metrics.apiKeySource)['subscription_verified'] !=
          true)
        'Subscription-only authentication was not verified for this run.',
    ];
    return {
      'project': p.id,
      'execution_id': e.id,
      'state': e.lifecycle,
      'principle':
          'Evidence only. The bridge does not judge architecture or accept '
          'work; ChatGPT decides, then records its decision with '
          'set_review_status.',
      '1_what_changed': {
        'files': files.length,
        'created': changes['created'],
        'modified': changes['modified'],
        'deleted': changes['deleted'],
        'by_role': {
          for (final r in ['implementation', 'test', 'documentation', 'other'])
            r: files.where((x) => role('${x['path']}') == r).length,
        },
      },
      '2_why_claude_says_it_changed_it': {
        'source': 'claims (${agentDisplayName(e.agent)} final report and the assignment text)',
        'final_report_excerpt': _clip(
          '${(results['claude_summary'] as Map)['text'] ?? '(none)'}',
          1200,
        ),
        'assignment_excerpt': File(e.promptPath).existsSync()
            ? _clip(redact(File(e.promptPath).readAsStringSync()), 600)
            : null,
      },
      '3_implementation_files': _cap([
        for (final x in implementation)
          {
            'path': x['path'],
            'change': x['change'],
            'added': x['added'],
            'deleted': x['deleted'],
          },
      ], 60),
      '4_tests_that_ran': _cap([
        for (final c in testRuns) _check(c)..remove('report'),
      ], 30),
      '5_what_failed': _cap([
        for (final x in errors.items.where(
          (x) =>
              x.classification == 'active_unresolved' ||
              x.classification == 'known_baseline',
        ))
          x.toJson(brief: true),
      ], 30),
      '6_resolved_with_verification': _cap([
        for (final x in errors.items.where(
          (x) => x.classification == 'corrected_and_verified',
        ))
          x.toJson(brief: true),
      ], 30),
      '7_not_tested': {
        'bridge_notes': (results['validation'] as Map)['not_run'],
        'changed_dart_files_without_a_matching_test_run': _cap(untested, 40),
        'note': wholeSuiteRan
            ? 'A whole-suite test run was observed, so no file is listed as untested.'
            : 'Heuristic: a changed lib file counts as tested only if its '
                  '<name>_test.dart was run or the whole suite ran.',
      },
      '8_architecture_watch_paths': watch.isEmpty
          ? {
              'configured': false,
              'note':
                  'No review_watch_paths are configured for this project, so '
                  'the bridge cannot flag architecture-sensitive files. '
                  'Changed top-level areas are listed instead.',
              'changed_areas': {
                for (final x in files) '${x['path']}'.split('/').first: true,
              }.keys.toList(),
            }
          : {'configured': true, 'matches': watch},
      '9_status_md': {
        'changed_by_task': status['changed_by_task'],
        'unchanged_since_task_finished': status['current_matches_task_result'],
        'headline': status['headline'],
        'test_numbers_claimed_in_status_md': claimed,
        'verified_test_numbers': verifiedNumbers,
        'note':
            'Compare the claimed numbers with the verified ones; the bridge does not reconcile prose.',
      },
      '10_ready_for_technical_review': {
        'evidence_complete': blockers.isEmpty,
        'blocking_conditions': blockers,
        'unresolved_errors': errors.counts()['active_unresolved'],
        'unverified_errors': errors.counts()['unverified'],
        'note':
            'Ready for review means the evidence is complete, not that the '
            'work is acceptable.',
      },
      'review': completions?.reviewOf(e),
    };
  }
}

/// How the execution agent authenticated for [e]: the bridge's pre-launch check plus
/// what the agent itself reported at start.
Map<String, Object?> authSummary(Execution e, String? initSource) {
  final a = e.auth;
  final preflightOk = a?['ok'] == true;
  final initOk = initSource == null || initSource == 'none';
  final isAgy = e.agent == AgentIds.agy || a?['method'] == 'antigravity-local';
  return {
    'pre_launch_check': a == null
        ? 'not recorded (the bridge version that ran it did not persist the check; see the API key source reported)'
        : (preflightOk ? 'passed' : 'failed: ${a['reason']}'),
    'method': a?['method'],
    'subscription': a?['subscription'],
    'claude_reported_api_key_source': initSource ?? '(not reported)',
    'subscription_verified': isAgy
        ? (preflightOk && initOk)
        : (initSource == 'none' && initOk && (a == null || preflightOk)),
  };
}

/// A bounded slice of [text] by lines, or the declaration of [symbol].
Map<String, Object?> textSlice(
  String path,
  String text, {
  int? startLine,
  int? endLine,
  String? symbol,
}) {
  final lines = text.split('\n');
  if (lines.length > 1 && lines.last.isEmpty) lines.removeLast();
  var start = (startLine ?? 1).clamp(1, lines.length);
  var end = (endLine ?? (start + maxLinesPerRead - 1)).clamp(
    start,
    lines.length,
  );
  String? symbolNote;
  if (symbol != null && symbol.isNotEmpty) {
    final range = symbolRange(lines, symbol);
    if (range == null) {
      return {
        'path': path,
        'line_count': lines.length,
        'symbol': symbol,
        'found': false,
        'note':
            'No declaration of "$symbol" found (best-effort search for class, function, method or variable declarations).',
      };
    }
    (start, end) = range;
    symbolNote = 'Best-effort declaration range by brace matching.';
  }
  if (end - start + 1 > maxLinesPerRead) end = start + maxLinesPerRead - 1;
  final buf = StringBuffer();
  var actualEnd = start - 1;
  for (var i = start; i <= end; i++) {
    final l = '${lines[i - 1]}\n';
    if (buf.length + l.length > _maxReadChars) break;
    buf.write(l);
    actualEnd = i;
  }
  return {
    'path': path,
    'line_count': lines.length,
    'start_line': start,
    'end_line': actualEnd,
    // True when the requested range (or declaration) was cut short.
    'truncated': actualEnd < end,
    if (symbol == null && actualEnd < lines.length)
      'next': 'start_line=${actualEnd + 1}',
    'symbol': ?symbol,
    'note': ?symbolNote,
    'content': redact(buf.toString()),
  };
}

/// Lines (1-based, inclusive) of the declaration of [symbol]: a class-like
/// declaration or a function/method definition, through its closing brace.
(int, int)? symbolRange(List<String> lines, String symbol) {
  final s = RegExp.escape(symbol);
  final patterns = [
    RegExp(
      r'^\s*(?:(?:abstract|sealed|base|final|interface)\s+)*(?:class|mixin|enum|extension(?:\s+type)?|typedef)\s+' +
          s +
          r'\b',
    ),
    RegExp(r'^\s*(?:def|function|fn|func)\s+' + s + r'\b'),
    // A definition (block or `=>` body), not a call: calls end in `;`
    // without a body and are often preceded by a keyword.
    RegExp(
      '${r'^\s*(?!(?:return|await|throw|if|else|new|yield)\b)'}'
      '${r'(?:[\w<>?,\[\]\s]+\s+)?(?:get\s+|set\s+)?'}$s'
      '${r'\s*(?:<[^>]*>)?\s*\((?:[^;]*$|.*\)\s*(?:async\s*)?(?:=>|\{))'}',
    ),
    RegExp(
      r'^\s*(?:static\s+|late\s+|final\s+|const\s+|var\s+)+[\w<>?,\s]*\b' +
          s +
          r'\s*=',
    ),
  ];
  for (final re in patterns) {
    for (var i = 0; i < lines.length; i++) {
      if (!re.hasMatch(lines[i])) continue;
      var depth = 0;
      var opened = false;
      for (var j = i; j < lines.length && j < i + 2000; j++) {
        for (final ch in lines[j].split('')) {
          if (ch == '{') {
            depth++;
            opened = true;
          } else if (ch == '}') {
            depth--;
          }
        }
        if (opened && depth <= 0) return (i + 1, j + 1);
        if (!opened &&
            (lines[j].trimRight().endsWith(';') ||
                (j > i + 2 && lines[j].trim().isEmpty))) {
          return (i + 1, j + 1);
        }
      }
      return (i + 1, (i + maxLinesPerRead).clamp(i + 1, lines.length));
    }
  }
  return null;
}

List<Object?> _cap(List<Object?> list, int n) =>
    list.length <= n ? list : [...list.take(n), '… ${list.length - n} more'];

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

/// What kind of files an execution changed, by path: application code
/// (`production`), tests, documentation, tooling and anything else. Lets
/// the owner see whether work changed production behavior or only tests,
/// research or notes.
/// production, tests, docs, tools or other, by path.
String changeKind(String p) =>
    RegExp(r'(^|/)(test|integration_test|test_driver)/|_test\.\w+$').hasMatch(p)
    ? 'tests'
    : RegExp(r'\.md$|(^|/)docs?/').hasMatch(p)
    ? 'docs'
    : RegExp(r'^(tool|tools|scripts|\.github)/').hasMatch(p)
    ? 'tools'
    : RegExp(r'^(lib|bin|src|app|android|ios|macos|linux|windows|web|assets|supabase)/|^pubspec\.yaml$').hasMatch(p)
    ? 'production'
    : 'other';

Map<String, Object?> changeScope(List<String> paths) {
  final counts = {
    'production': 0,
    'tests': 0,
    'docs': 0,
    'tools': 0,
    'other': 0,
  };
  for (final p in paths) {
    final kind = changeKind(p);
    counts[kind] = counts[kind]! + 1;
  }
  final changed = [
    for (final MapEntry(:key, :value) in counts.entries)
      if (value > 0) key,
  ];
  return {
    ...counts,
    'production_changed': counts['production']! > 0,
    'summary': changed.isEmpty
        ? 'no files changed'
        : counts['production']! > 0
        ? 'changed application code'
        : '${changed.join(', ')} only; no application code',
  };
}

/// Whether a failing check counts as inherited from a configured name list alone. It never does: names prove nothing about why
/// a test fails. A baseline failure is recognized only through an audited explanation (`known_baseline` resolution) that bound
/// it to retained baseline evidence; the name-list comparison remains a visible, unverified claim.
bool _inheritedVerified(Map<String, Object?> c) => false;
