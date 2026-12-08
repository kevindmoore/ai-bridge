import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../execution/manager.dart';
import '../log.dart';
import '../state_lock.dart';
import '../state_file.dart';
import '../security/redact.dart';
import 'bridge_constants.dart';
import 'decision_presentation.dart';
import 'canonical.dart';
import 'successor_verification.dart' show followupLinkOf, successorLinkProblem, verificationRuns;
import 'lineage.dart';
import 'review_service.dart' show changeKind;
import 'evidence_explanations.dart' show changedPaths;

const reviewStatuses = ['not_reviewed', 'reviewed', 'needs_correction'];

/// A supplemental independent disposition never rewrites the original review.
/// Recheck it against current facts, including after evidence reclassification.
String? rejectedExperimentProblem(Execution e, Map<String, Object?> record) {
  final review = record['review'] as Map? ?? const {};
  final d = record['review_disposition'] as Map? ?? const {};
  if (d['outcome'] != 'valid_rejected_experiment' ||
      d['review_at'] != review['at'] ||
      review['status'] != 'reviewed' ||
      review['acceptance_met'] != false ||
      !const ['reverted', 'isolated'].contains(d['candidate_disposition']) ||
      '${d['hypothesis_id'] ?? ''}'.trim().isEmpty ||
      (e.continuation?['hypothesis_id'] != null &&
          e.continuation?['hypothesis_id'] != d['hypothesis_id'])) {
    return 'A valid rejected experiment needs an explicit disposition bound to its reviewed, unmet-product-acceptance decision.';
  }
  return retainedEvidenceProblem(e, record);
}

/// The facts a disposition of an unmet-acceptance review stands on, shared by every kind: finalized retained evidence,
/// at least one verified passing check, no unresolved failure, regression or defect, and the production baseline
/// preserved; a rejected experiment has no open issue.
String? retainedEvidenceProblem(Execution e, Map<String, Object?> record) {
  final review = record['review'] as Map? ?? const {};
  final v = record['verification'] as Map? ?? const {};
  if (e.state != ExecutionState.completed ||
      v['evidence_finalized'] != true ||
      !File(e.evidencePath).existsSync() ||
      !File(e.diffPath).existsSync() ||
      !File(e.stdoutPath).existsSync() ||
      ((v['checks_passed'] as int?) ?? 0) < 1) {
    return 'A disposition needs finalized retained evidence and at least one verified passing check.';
  }
  // Historical failures may remain only with explicit, internally consistent
  // resolution links. Unexplained counters never inherit a zero unresolved count.
  if (v.containsKey('unresolved_checks_failed')) {
    final links = (v['check_resolutions'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    final ids = links.map((x) => x['event_id']).toSet();
    if (ids.length != links.length ||
        links.any(
          (x) =>
              x['event_id'] == null ||
              (x['resolution'] as Map?)?['event_id'] == null,
        ) ||
        ((v['checks_failed'] as int? ?? 0) +
                (v['checks_command_error'] as int? ?? 0)) !=
            (v['unresolved_checks_failed'] as int? ?? 0) +
                links
                    .where(
                      (x) => const [
                        'failed',
                        'command_error',
                      ].contains(x['original_status']),
                    )
                    .length ||
        (v['checks_unknown'] as int? ?? 0) !=
            (v['unresolved_checks_unknown'] as int? ?? 0) +
                links.where((x) => x['original_status'] == 'unknown').length) {
      return 'Historical failed or unknown checks require complete verified resolution links.';
    }
  }
  if ((review['open_issues'] as List? ?? const []).isNotEmpty) {
    return 'Open engineering defects require correction; a rejected candidate does not erase them.';
  }
  final errors = record['errors'] as Map? ?? const {};
  if ((v['unresolved_checks_failed'] ?? v['checks_failed']) != 0 ||
      (v['unresolved_checks_unknown'] ?? v['checks_unknown']) != 0 ||
      record['new_regressions'] != 0 ||
      record['unresolved_new'] != 0 ||
      errors['active_unresolved'] != 0 ||
      errors['unverified'] != 0) {
    final blockers = (v['blockers'] as List? ?? const [])
        .whereType<Map>()
        .toList();
    return 'Failed, unknown or unverified checks and unresolved defects cannot be relabeled as a disposition of an unmet review.'
        '${blockers.isEmpty ? '' : ' Blocking: ${[for (final b in blockers.take(6)) '${b['evidence_id']}${b['step'] == null ? '' : '/${b['step']}'} (${b['classification']}: ${'${b['reason']}'.length > 100 ? '${'${b['reason']}'.substring(0, 100)}…' : b['reason']})'].join('; ')}${blockers.length > 6 ? '; and ${blockers.length - 6} more' : ''}.'}';
  }
  final changes = record['change_scope'] as Map? ?? const {};
  var unaccounted = const <String>[];
  if (changes['other'] != 0) {
    try {
      unaccounted = [
        for (final p in changedPaths(e))
          if (changeKind(p) == 'other') p,
      ]..sort();
    } catch (_) {
      unaccounted = const ['(the execution\'s change record is unreadable)'];
    }
  }
  if (changes['production_changed'] != false ||
      changes['production'] != 0 ||
      unaccounted.isNotEmpty) {
    return 'The previous production baseline must be preserved; retained production or unclassified changes need engineering review${unaccounted.isEmpty ? '' : ' (unclassified: ${unaccounted.take(5).join(', ')}${unaccounted.length > 5 ? ', …' : ''})'}.';
  }
  return null;
}

bool validRejectedExperiment(Execution e, Map<String, Object?> record) =>
    (record['review_disposition'] as Map?)?['outcome'] ==
        'valid_rejected_experiment' &&
    rejectedExperimentProblem(e, record) == null;

String engineeringOutcome(Execution e, Map<String, Object?> record) {
  if (validRejectedExperiment(e, record)) return 'valid_rejected_experiment';
  final review = record['review'] as Map? ?? const {};
  if (review['status'] == 'needs_correction') return 'defective_work';
  if (review['status'] == 'reviewed' && review['acceptance_met'] == true) {
    return 'milestone_achieved';
  }
  return 'unclassified_review';
}

/// The independent facts about a finished execution, kept apart so none stands in for another: whether it finished,
/// whether its retained evidence is valid, whether the investigation or engineering assignment is complete, whether the
/// hypothesis met its criteria, what happened to the candidate, and what the owner report does and does not prove.
/// A scientifically rejected hypothesis is a completed investigation; only an actual defect needs correction.
Map<String, Object?> outcomeFacets(
  Execution e,
  Map<String, Object?> record, {
  Map? continuation,
}) {
  final review = record['review'] as Map? ?? const {};
  final v = record['verification'] as Map? ?? const {};
  final changes = record['change_scope'] as Map? ?? const {};
  final disposition = record['review_disposition'] as Map?;
  final outcome = engineeringOutcome(e, record);
  final finished = !isActive(e.state);
  final failed =
      (v['unresolved_checks_failed'] ?? v['checks_failed'] ?? 0) != 0;
  final unknown =
      (v['unresolved_checks_unknown'] ?? v['checks_unknown'] ?? 0) != 0;
  final passed = ((v['checks_passed'] as int?) ?? 0) > 0;
  final evidenceState = !finished || v['evidence_finalized'] != true
      ? 'incomplete'
      : failed || unknown
      ? 'invalid_or_unverified'
      : passed
      ? 'valid'
      : 'no_checks_recorded';
  final reviewed = review['status'] == 'reviewed';
  final report = record['owner_report'] as Map?;
  return {
    'execution': {'finished': finished, 'state': e.lifecycle},
    'evidence': {
      'state': evidenceState,
      'finalized': v['evidence_finalized'] == true,
      'verified_checks': v['checks_passed'] ?? 0,
      'unit_tests_required':
          changes['production_changed'] == true ||
          (changes['tests'] ?? 0) != 0 ||
          (changes['tools'] ?? 0) != 0,
    },
    'investigation': switch (outcome) {
      'valid_rejected_experiment' || 'milestone_achieved' => 'completed',
      'defective_work' => 'needs_correction',
      _ =>
        !finished
            ? 'running'
            : reviewed
            ? 'awaiting_disposition'
            : 'awaiting_review',
    },
    'hypothesis': switch (outcome) {
      'valid_rejected_experiment' => 'rejected',
      'milestone_achieved' => 'met',
      _ =>
        reviewed && review['acceptance_met'] == false
            ? 'not_met_unclassified'
            : 'undetermined',
    },
    'acceptance_met': review['acceptance_met'],
    'review_at': review['at'],
    'candidate':
        disposition?['candidate_disposition'] ??
        (changes['production_changed'] == true
            ? 'retained_changes'
            : 'no_production_change'),
    'owner_report': {
      'recorded': report != null,
      'basis': report == null
          ? null
          : 'ChatGPT\'s statement that it posted a report',
      'publication_confirmed': 'unknown',
      'owner_receipt': 'unknown',
    },
    'next': continuation == null
        ? null
        : {
            'state': continuation['state'],
            // `authorized` is retained for older readers and means only that authority would permit a successor.
            'authorized': continuation['authorized'],
            'authority_permits':
                continuation['authority_permits'] ?? continuation['authorized'],
            'actionable': continuation['actionable'],
            'actionable_state': continuation['actionable_state'],
            'stages': continuation['stages'],
            'blocked_by': continuation['blocked_by'],
            'reason': continuation['blocked_because'],
          },
  };
}

/// An existing proposal can retain its identity across strictly additive
/// integrity recognition and disposition of the same rejected experiment.
/// Review, errors, scope and every pre-existing verification fact stay bound.
bool reviewEvidenceMatches(
  Execution e,
  Map<String, Object?> record,
  Object? expected,
) {
  if (expected == null || expected == Execution.reviewEvidenceIdentity(record)) {
    return true;
  }
  for (final a
      in (record['review_amendments'] as List? ?? const []).whereType<Map>()) {
    final previous = a['previous_review'];
    if (a['kind'] != 'clear_documentation_architecture_hold' ||
        previous is! Map ||
        previous['status'] != 'needs_correction' ||
        previous['acceptance_met'] != false ||
        previous['architecture_concerns'] != true ||
        previous['user_decision_required'] == true) {
      continue;
    }
    if (canonicalSha256(record['review']) !=
        canonicalSha256({
          ...previous,
          'architecture_concerns': false,
        })) {
      continue;
    }
    final prior = Execution.reviewEvidenceIdentity({
      ...record,
      'review': previous,
    });
    if (prior == expected && prior == a['previous_evidence_identity']) {
      return true;
    }
  }
  // Classifying the SAME unmodified review as a valid rejected experiment (its evidence contract verified by the Bridge) only
  // adds the disposition: every other bound fact is exactly what the proposal was saved against. Anything else changed => stale.
  if (record['review_disposition'] is Map &&
      validRejectedExperiment(e, record) &&
      expected ==
          Execution.reviewEvidenceIdentity(
            {...record}..remove('review_disposition'),
          )) {
    return true;
  }
  for (final rec
      in (record['evidence_reconciliations'] as List? ?? const [])
          .whereType<Map>()) {
    if (rec['review_at'] == (record['review'] as Map?)?['at'] &&
        rec['previous_evidence_identity'] == expected &&
        ((record['new_regressions'] as int?) ?? 0) == 0 &&
        (((record['verification'] as Map?)?['unresolved_checks_failed']
                    as int?) ??
                ((record['verification'] as Map?)?['checks_failed'] as int?) ??
                0) ==
            0) {
      return true;
    }
  }
  for (final audit
      in (record['reclassifications'] as List? ?? const []).whereType<Map>()) {
    final prev = audit['previous'];
    if (prev is Map &&
        ((record['new_regressions'] as int?) ?? 0) == 0 &&
        (((record['verification'] as Map?)?['unresolved_checks_failed']
                    as int?) ??
                ((record['verification'] as Map?)?['checks_failed'] as int?) ??
                0) ==
            0) {
      final candidate = {
        ...record,
        ...Map<String, Object?>.from(prev),
      };
      if (Execution.reviewEvidenceIdentity(candidate) == expected ||
          Execution.reviewEvidenceIdentity(
                {...candidate}..remove('review_disposition'),
              ) ==
              expected) {
        return true;
      }
    }
  }
  return false;
}

/// Version of the shared evidence classifier (test outcomes, failure
/// resolution, error classification) that wrote a record's derived facts.
/// Raise it when that classification changes: [CompletionStore.reconcile]
/// then recomputes the derived facts of finalized executions from their
/// unchanged evidence, so every consumer reads one current answer.
/// 2: change-aware runner reports and per-file coverage (2026-10-27).
/// 3: `bridge_test` per-file results from the Bridge's own run reports
/// (inputs unchanged while they ran), coverage from the complete command
/// (never a clipped one), mixed runs' passing files, verified negative
/// controls, and the scope of each execution's changes (2026-10-30).
// 4: here-document source imports are not executed tests; an analyzer pass
// without a test verdict cannot resolve a test failure (2026-10-31).
// 5: an analyzer run is judged by the project-relative directory it really ran in (the shell's directory is tracked
// across the execution's commands), so a later clean analysis of the same directory supersedes an earlier failure however
// either spelled it; an unresolvable directory never supersedes anything (2026-11-03).
// 6: standalone Dart test scripts (`dart [--packages=...] test/..._test.dart`) and project guard scripts
// (`dart [--packages=...] tool/check_*.dart`) are classified as checks from their own summary lines (2026-11-12).
const evidenceClassifier = 6;

/// The record fields derived from evidence by the classifier; the only
/// ones a reclassification replaces. Review, notification, review requests
/// and `recorded_at` are never touched.
const classifiedFields = [
  'verification',
  'errors',
  'error_count',
  'unresolved_new',
  'unresolved_carried_over',
  'denials_needing_user',
  'new_regressions',
  'denied_commands',
  'unresolved_items',
  'recovery',
  'change_scope',
];

/// Facts the completion record needs, computed by the review service.
typedef CompletionFacts = Future<Map<String, Object?>> Function(Execution e);

/// Sends a local notification; returns a short description of the channel
/// used, or throws.
typedef NotificationSender =
    Future<String> Function(
      String title,
      String message,
      NotificationClick? click,
    );

/// What clicking a notification does: open [url] (the ChatGPT conversation
/// or the dashboard) after copying [clipboard] (a ready review prompt).
class NotificationClick {
  NotificationClick(this.id, this.url, {this.clipboard});

  /// Execution id; one notification per execution (a resend replaces it).
  final String id;
  final String url;
  final String? clipboard;
}

/// One compact `completion.json` per finished execution, written exactly
/// once: when the execution manager reports a terminal state, and on
/// startup for executions that finished while the bridge was down. The
/// record also holds ChatGPT's review status and the notification state,
/// so dashboards and notifications survive restarts without duplicates.
class CompletionStore {
  CompletionStore(
    this.manager, {
    required this.facts,
    this.sender,
    this.dashboardUrl,
    this.chatgptUrl,
    this.connectivityIssue,
  });

  final ExecutionManager manager;
  final CompletionFacts facts;

  /// Null when local notifications are disabled (the default).
  final NotificationSender? sender;
  final String? Function(Execution e)? dashboardUrl;

  /// The orchestrating ChatGPT conversation; when set, a notification click
  /// opens it with a review prompt on the clipboard.
  final String? chatgptUrl;

  /// Why ChatGPT cannot reach the bridge right now (tunnel down), or null.
  final String? Function()? connectivityIssue;

  /// Called once per execution that finished while monitoring was enabled
  /// (after its record is written): queues the completion event.
  void Function(Execution e)? onCompleted;

  final StreamController<Map<String, Object?>> _updates =
      StreamController.broadcast();
  final Set<String> _recording = {};
  bool _disposed = false;
  StreamSubscription<String>? _sub;
  DateTime? _enabledAt;

  /// Completion records and review-status changes, for live dashboards.
  Stream<Map<String, Object?>> get updates => _updates.stream;

  String get _markerPath =>
      '${manager.config.stateDir}/completion_monitor.json';

  /// When completion monitoring was first enabled. Executions that finished
  /// earlier get a record but never a notification.
  DateTime get enabledAt {
    if (_enabledAt != null) return _enabledAt!;
    final f = File(_markerPath);
    if (f.existsSync()) {
      try {
        _enabledAt = DateTime.parse(
          (jsonDecode(f.readAsStringSync()) as Map)['enabled_at'] as String,
        );
        return _enabledAt!;
      } catch (_) {}
    }
    _enabledAt = DateTime.now().toUtc();
    f.writeAsStringSync(
      jsonEncode({'enabled_at': _enabledAt!.toIso8601String()}),
    );
    return _enabledAt!;
  }

  /// Subscribes to lifecycle changes, then reconciles executions that
  /// finished while nothing was listening (including during startup).
  Future<void> start() async {
    enabledAt;
    _sub = manager.lifecycleChanges.listen((id) {
      final e = manager.get(id);
      if (e != null && !isActive(e.state)) unawaited(record(e));
    });
    await reconcile();
  }

  Future<void> reconcile() async {
    for (final e in manager.recent(null, limit: 100000)) {
      if (isActive(e.state)) continue;
      final r = read(e);
      if (r == null) {
        await record(e);
      } else if ((r['notification'] as Map?)?['state'] == 'pending') {
        await _deliver(e, r);
      } else if ((r['notification'] as Map?)?['state'] == 'sending') {
        // Interrupted mid-send: never risk a duplicate.
        _update(e, (r) {
          r['notification'] = {
            ...(r['notification'] as Map).cast<String, Object?>(),
            'state': 'unknown',
            'note': 'The bridge stopped while sending; not resent.',
          };
        });
      }
      await reclassify(e);
    }
  }

  /// Recomputes the derived facts ([classifiedFields]) of [e]'s record when
  /// an older classifier wrote them. The values they replace are kept in
  /// `reclassifications` (audit); the events themselves are never changed,
  /// and an execution whose facts cannot be computed keeps its record.
  Future<void> reclassify(Execution e, {bool force = false}) async {
    final before = read(e);
    if (before == null ||
        !force && before['classifier'] == evidenceClassifier) {
      return;
    }
    if (before.containsKey('facts_error')) return;
    final Map<String, Object?> f;
    try {
      f = await facts(e);
    } catch (err) {
      log('Could not reclassify ${e.id}: ${redact('$err')}');
      return;
    }
    if (_disposed) return;
    // Read again after the await: a review recorded meanwhile is kept.
    _update(e, (r) {
      final previous = {
        for (final k in classifiedFields)
          if (jsonEncode(r[k]) != jsonEncode(f[k])) k: r[k],
      };
      for (final k in classifiedFields) {
        if (f.containsKey(k)) r[k] = f[k];
      }
      r['classifier'] = evidenceClassifier;
      if (previous.isNotEmpty) {
        r['reclassifications'] = [
          ...((r['reclassifications'] as List?) ?? const []),
          {
            'at': DateTime.now().toUtc().toIso8601String(),
            'classifier': evidenceClassifier,
            'previous': previous,
          },
        ];
        log('Reclassified ${e.id}: ${previous.keys.join(', ')} changed.');
      }
    });
  }

  String _path(Execution e) => '${e.dir}/completion.json';

  Map<String, Object?>? read(Execution e) {
    final r = readStateJson(_path(e));
    if (r.missing) return null;
    // A damaged record is never "no record": it is returned as a fault marker (no review, no fields) that writers
    // refuse to overwrite and the continuation treats as a block.
    if (r.fault != null) return faultMarker(r.fault!);
    if (r.map case final map?) {
      if (isAbandonedLaunch(e) &&
          (map['review'] as Map?)?['status'] == 'not_reviewed') {
        map['review'] = {
          'status': 'not_applicable',
          'reason':
              'Execution was cancelled or abandoned before starting a process (${e.lifecycle}).',
        };
        _write(e, map);
        _emit(e, map);
      }
      return map;
    }
    return null;
  }

  /// The fault of [e]'s completion record, or null when it is missing or readable.
  StateFault? fault(Execution e) => readStateJson(_path(e)).fault;

  void _write(Execution e, Map<String, Object?> r) {
    if (_disposed) return; // Shutting down: the next start reconciles.
    guardWrite(_path(e));
    writeAtomic(_path(e), const JsonEncoder.withIndent('  ').convert(r));
  }

  void _update(Execution e, void Function(Map<String, Object?> r) change) {
    // The read-modify-write is one step under the record's cross-process lock: a second writer (another process, or
    // a recovery path) waits for this short synchronous change instead of overwriting it with an older copy.
    final r = StateLock.run('${_path(e)}.lock', () {
      final r = read(e);
      if (r == null) return null;
      if (faultOf(r) != null) throw readStateJson(_path(e)).fault!;
      change(r);
      _write(e, r);
      return r;
    });
    if (r != null) _emit(e, r);
  }

  /// Writes the completion record for [e] if it has none yet. Returns the
  /// record (existing or new); null while [e] is still active.
  Future<Map<String, Object?>?> record(Execution e) async {
    if (isActive(e.state)) return null;
    final existing = read(e);
    if (existing != null) return existing;
    if (!_recording.add(e.id)) return null; // Already being written.
    try {
      if (_disposed) return null;
      // Evidence problems never break completion detection itself.
      final Map<String, Object?> f = await facts(e).catchError(
        (Object err) => <String, Object?>{'facts_error': redact('$err')},
      );
      if (_disposed) return null;
      final finished = e.finishedAt ?? DateTime.now().toUtc();
      final historical = finished.isBefore(enabledAt);
      final notify = sender != null && !historical;
      final r = <String, Object?>{
        'execution_id': e.id,
        'project_id': e.projectId,
        'final_state': e.lifecycle,
        'finished_at': finished.toIso8601String(),
        'recorded_at': DateTime.now().toUtc().toIso8601String(),
        ...f,
        'classifier': evidenceClassifier,
        // Runs that finished before review tracking existed are not listed
        // as awaiting review; ChatGPT can still review them explicitly.
        // Launches that finished without starting a process did no work and
        // have no evidence or review obligations.
        'review': {
          'status': isAbandonedLaunch(e)
              ? 'not_applicable'
              : historical
                  ? 'not_tracked'
                  : 'not_reviewed',
          if (isAbandonedLaunch(e))
            'reason':
                'Execution was cancelled or abandoned before starting a process (${e.lifecycle}).',
        },
        'review_requests': {'count': 0},
        'notification': notify
            ? {'state': 'pending'}
            : {
                'state': 'not_sent',
                'reason': historical
                    ? 'Finished before completion monitoring was enabled.'
                    : 'Local notifications are disabled in config.',
              },
      };
      if (read(e) != null) return read(e); // Lost a race; keep the first.
      _write(e, r);
      log(
        'Completion recorded for ${e.id}: ${e.lifecycle}'
        '${notify ? '; notifying' : ''}.',
      );
      _emit(e, r);
      if (!historical) onCompleted?.call(e);
      if (notify && !_disposed) await _deliver(e, r);
      return read(e);
    } finally {
      _recording.remove(e.id);
    }
  }

  /// At most once: marked "sending" before the attempt, so a crash during
  /// delivery can never cause a second notification.
  Future<void> _deliver(Execution e, Map<String, Object?> r) async {
    final send = sender;
    if (send == null) return;
    _update(e, (r) => r['notification'] = {'state': 'sending'});
    final text = notificationText(e, r);
    try {
      final channel = await send(text.$1, text.$2, click(e));
      _update(
        e,
        (r) => r['notification'] = {
          'state': 'sent',
          'channel': channel,
          'at': DateTime.now().toUtc().toIso8601String(),
          'text': '${text.$1} ${text.$2}',
        },
      );
    } catch (err) {
      log('Completion notification for ${e.id} failed: $err');
      _update(
        e,
        (r) => r['notification'] = {'state': 'failed', 'error': redact('$err')},
      );
    }
  }

  /// Title and body: counts and states only, never source or secrets.
  (String, String) notificationText(Execution e, Map<String, Object?> r) {
    final name = manager.config.project(e.projectId)?.name ?? e.projectId;
    final files = r['changed_files'];
    final unresolved = (r['errors'] as Map?)?['active_unresolved'] ?? 0;
    final denials = ((r['denied_commands'] as List?) ?? const []).length;
    String plural(Object? n, String word) => '$n $word${n == 1 ? '' : 's'}';
    final offline = connectivityIssue?.call();
    return (
      '$name finished',
      'Execution ${e.lifecycle}; '
          '${files == null ? 'no file snapshot' : '${plural(files, 'file')} changed'}; '
          '${plural(unresolved, 'unresolved error')}'
          '${denials > 0 ? '; ${plural(denials, 'permission denial')}' : ''}. '
          '${offline == null ? 'Ready for ChatGPT review.' : 'ChatGPT cannot reach the bridge yet: $offline.'}',
    );
  }

  /// The prompt copied for the user to paste into ChatGPT. Built only from
  /// validated ids, so it is safe to pass to a shell command.
  static String reviewPrompt(Execution e) {
    final agentName = agentDisplayName(e.agent);
    return '$agentName finished execution ${e.id} for ${e.projectId}. '
        'Call get_pending_handoff, review the verified evidence, record your '
        'decision with set_review_status, and propose the next step.';
  }

  NotificationClick? click(Execution e) {
    if (chatgptUrl != null) {
      return NotificationClick(e.id, chatgptUrl!, clipboard: reviewPrompt(e));
    }
    final dash = dashboardUrl?.call(e);
    return dash == null ? null : NotificationClick(e.id, dash);
  }

  Map<String, Object?> reviewOf(Execution e) {
    final r = read(e);
    final abandoned = isAbandonedLaunch(e);
    return {
      ...((r?['review'] as Map?)?.cast<String, Object?>() ?? {
        'status': isActive(e.state)
            ? 'not_finished'
            : abandoned
                ? 'not_applicable'
                : 'not_reviewed',
        if (abandoned)
          'reason':
              'Execution was cancelled or abandoned before starting a process (${e.lifecycle}).',
      }),
      'requests': r?['review_requests'],
    };
  }

  /// Notes that ChatGPT read review evidence for [e] (no content stored).
  /// Records that a ChatGPT run posted the owner-facing report of [e] in
  /// its own chat (the MCP Events Work chat). The run's statement, not a
  /// delivery the Bridge observed. Idempotent: the first report is kept and
  /// a repeat only counts; a later report that adds a successor or a
  /// decision updates those fields. Returns the stored report.
  Map<String, Object?> recordOwnerReport(
    Execution e,
    Map<String, Object?> report,
  ) {
    Map<String, Object?>? out;
    _update(e, (r) {
      final before = (r['owner_report'] as Map?)?.cast<String, Object?>();
      out = before == null
          ? {...report, 'repeats': 0}
          : {
              ...before,
              'successor_execution_id':
                  report['successor_execution_id'] ??
                  before['successor_execution_id'],
              'decision_id': report['decision_id'] ?? before['decision_id'],
              'repeats': ((before['repeats'] as int?) ?? 0) + 1,
              'last_at': report['recorded_at'],
            };
      r['owner_report'] = out;
    });
    return out ?? const {};
  }

  /// Records that ChatGPT could not post (or could not confirm posting) the
  /// owner report of [e]. This is not a report: `owner_report` stays absent so
  /// the report remains pending and recoverable, and a later successful report
  /// is recorded normally beside this history. It changes no review, approves
  /// nothing and starts nothing. Returns the stored failure list.
  List<Map<String, Object?>> recordOwnerReportFailure(
    Execution e,
    Map<String, Object?> failure,
  ) {
    var out = <Map<String, Object?>>[];
    _update(e, (r) {
      final prior = [
        for (final f in (r['owner_report_failures'] as List?) ?? const [])
          (f as Map).cast<String, Object?>(),
      ];
      // An identical repeat of the last failure adds nothing; no cap is applied.
      out =
          prior.isNotEmpty &&
              prior.last['reason'] == failure['reason'] &&
              prior.last['event_id'] == failure['event_id']
          ? prior
          : [...prior, failure];
      r['owner_report_failures'] = out;
    });
    return out;
  }

  /// The project state the Bridge observed right after an owner report
  /// was recorded (after any continuation it caused), kept beside the
  /// report so a stale report is visible as such.
  void noteObservedState(Execution e, Map<String, Object?> observed) {
    _update(e, (r) {
      final report = (r['owner_report'] as Map?)?.cast<String, Object?>();
      if (report == null) return;
      r['owner_report'] = {...report, 'observed_state': observed};
    });
  }

  void noteReviewRequest(Execution e, String tool) {
    if (read(e) == null) return;
    _update(e, (r) {
      final q = ((r['review_requests'] as Map?) ?? const {})
          .cast<String, Object?>();
      r['review_requests'] = {
        'count': ((q['count'] as int?) ?? 0) + 1,
        'last_at': DateTime.now().toUtc().toIso8601String(),
        'last_tool': tool,
      };
    });
  }

  /// Explicit post-review outcomes are distinct from acceptance and owner reports.
  /// Version-check inside the atomic update so a stale reviewer cannot close a new review.
  void recordPostReview(Execution e, Map<String, Object?> decision) {
    _update(e, (r) {
      if ((r['review'] as Map?)?['at'] != decision['review_at']) {
        throw StateError(
          'The review changed; read its current version before recording the next action.',
        );
      }
      final previous = r['post_review'] as Map?;
      if (previous != null &&
          previous['review_at'] == decision['review_at'] &&
          previous['effort_id'] == decision['effort_id']) {
        if (previous['outcome'] != decision['outcome'] ||
            previous['reason'] != decision['reason'] ||
            previous['decision_id'] != decision['decision_id']) {
          throw StateError(
            'A different post-review outcome is already recorded for this review.',
          );
        }
        return;
      }
      if (previous != null) {
        r['post_review_history'] = [
          ...(r['post_review_history'] as List? ?? []),
          previous,
        ];
      }
      r['post_review'] = decision;
    });
  }

  /// Appends an evidence-gated experimental disposition to an existing review.
  /// Its status, timestamp, acceptance and history remain byte-for-byte intact.
  void recordRejectedExperiment(Execution e, Map<String, Object?> disposition) {
    _update(e, (r) {
      final problem = rejectedExperimentProblem(e, {
        ...r,
        'review_disposition': disposition,
      });
      if (problem != null) throw StateError(problem);
      final before = r['review_disposition'] as Map?;
      if (before != null && before['review_at'] == disposition['review_at']) {
        if (before['hypothesis_id'] != disposition['hypothesis_id'] ||
            before['candidate_disposition'] !=
                disposition['candidate_disposition']) {
          throw StateError(
            'The experimental disposition for this review is already recorded; its identity cannot be changed.',
          );
        }
        return;
      }
      if (before != null) {
        r['review_disposition_history'] = [
          ...(r['review_disposition_history'] as List? ?? []),
          before,
        ];
      }
      r['review_disposition'] = disposition;
    });
  }


  /// Puts the record back exactly as [snapshot] (read just before a multi-part audited write that was then refused).
  void restoreRecord(Execution e, Map<String, Object?> snapshot) =>
      _update(e, (r) {
        r
          ..clear()
          ..addAll(snapshot);
      });

  /// Why the project moved on past [e] for reconciliation, or null. With [successor] (a finished verification run of
  /// [e]: its explicitly linked verification successor, or a recorded evidence follow-up in its verification chain),
  /// the chain of verification runs may follow [e] as long as its last run is the project's latest work, nothing else
  /// follows it and no task is active; any other successor, active work or newer execution still refuses.
  String? reconciliationMovedOn(Execution e, {Execution? successor}) {
    if (manager.activeFor(e.projectId) != null) {
      return 'A task is active in the project; reconciliation waits until it finishes.';
    }
    final occupying = occupyingSuccessor(manager, e);
    if (successor == null) {
      return _superseded(e) || occupying != null
          ? 'Reconciliation requires the latest finished execution without an active task or occupying successor.'
          : null;
    }
    final reviewAt = (read(e)?['review'] as Map?)?['at'];
    final link = successorLinkProblem(manager, e, successor, reviewAt);
    if (link != null) return link;
    final chain = verificationRuns(manager, e, reviewAt);
    if (!chain.runs.any((x) => x.id == successor.id) ||
        chain.beyond != null ||
        manager.recent(e.projectId, limit: 1).firstOrNull?.id != chain.runs.last.id) {
      return 'The project moved on past the verification run ${successor.id}${chain.beyond == null ? '' : ' (${chain.beyond!.id} follows the verification chain)'}; only the latest work can supply evidence.';
    }
    return null;
  }

  /// The original execution whose verification chain ends at [latest] (its direct linked verification successor or a
  /// recorded evidence follow-up), when that original may be closed now; see [verificationCloseoutProblem]. Else null.
  Execution? verificationCloseoutOriginal(Execution latest) {
    final named = (latest.continuation?['evidence_followup'] as Map?)?['original_execution_id'] ?? latest.continuation?['predecessor'];
    final original = named is String ? manager.get(named) : null;
    return original == null || verificationCloseoutProblem(original, latest) != null ? null : original;
  }

  /// Why [original] cannot be closed through its verification chain now that [latest] is the project's latest work,
  /// or null. Closing an experiment whose evidence was verified by linked verification runs is allowed only after the
  /// final run's independent review: [original] must hold a valid rejected-experiment disposition of its current review
  /// (which itself requires every evidence item verified), the chain must end at [latest] with nothing beyond it and no
  /// task active, and every run must be finished, reviewed, and verification-only (a recorded evidence follow-up, or a
  /// run that changed no code: documentation at most); the final review must accept it. Reads only.
  String? verificationCloseoutProblem(Execution original, Execution latest) {
    final record = read(original);
    if (record == null) return '${original.id} has no completion record.';
    if ((record['review_disposition'] as Map?)?['outcome'] != 'valid_rejected_experiment') {
      return '${original.id} has no recorded valid_rejected_experiment disposition.';
    }
    if (manager.activeFor(original.projectId) != null) return 'A task is active in the project.';
    final chain = verificationRuns(manager, original, (record['review'] as Map?)?['at']);
    if (chain.runs.isEmpty || chain.runs.last.id != latest.id) {
      return '${latest.id} is not the last verification run of ${original.id}'
          '${chain.beyond == null ? '' : ' (${chain.beyond!.id} follows the verification chain)'}.';
    }
    if (chain.beyond != null || manager.recent(original.projectId, limit: 1).firstOrNull?.id != latest.id) {
      return 'The project moved on past the verification run ${latest.id}.';
    }
    for (final r in chain.runs) {
      final run = read(r);
      final review = run?['review'] as Map?;
      final scope = run?['change_scope'] as Map? ?? const {};
      if (isActive(r.state) || !isFinishedWork(r)) return 'Verification run ${r.id} has not finished.';
      if (followupLinkOf(original, r) == null &&
          (run == null || scope['production_changed'] != false || [scope['production'], scope['tests'], scope['tools'], scope['other']].any((n) => n != 0))) {
        return '${r.id} changed code, so it is not a verification-only run of ${original.id}.';
      }
      if (review?['status'] != 'reviewed') {
        return 'Verification run ${r.id} has no recorded independent review${r.id == latest.id ? ' yet; close ${original.id} after reviewing it' : ''}.';
      }
    }
    if ((read(latest)?['review'] as Map?)?['acceptance_met'] != true) {
      return 'The final verification run ${latest.id} was not accepted by its review.';
    }
    final problem = rejectedExperimentProblem(original, record);
    return problem == null ? null : 'The disposition of ${original.id} no longer holds: $problem';
  }

  Map<String, Object?> previewEvidenceReconciliation(
    Execution e,
    Map<String, Object?> facts,
    int generation, {
    Execution? verificationSuccessor,
    List<Map<String, Object?>> successorBindings = const [],
  }) {
    final record = read(e);
    if (record == null || isActive(e.state) || !isFinishedWork(e)) {
      throw StateError(
        'Reconciliation requires the latest finished execution without an active task or occupying successor.',
      );
    }
    final moved = reconciliationMovedOn(e, successor: verificationSuccessor);
    if (moved != null) throw StateError(moved);
    final changes = {
      for (final k in classifiedFields)
        if (facts.containsKey(k) &&
            canonicalSha256(record[k]) !=
                canonicalSha256(facts[k]))
          k: {'before': record[k], 'after': facts[k]},
    };
    final body = <String, Object?>{
      'execution_id': e.id,
      'review_at': (record['review'] as Map?)?['at'],
      'record_identity': Execution.reviewEvidenceIdentity(record),
      'generation': generation,
      'evidence_files': {
        for (final path in [e.stdoutPath, e.diffPath, e.evidencePath])
          path: sha256Hex(File(path).readAsBytesSync()),
      },
      'changes': changes,
      if (verificationSuccessor != null) ...{
        'verification_successor': verificationSuccessor.id,
        'successor_bindings': successorBindings,
      },
    };
    return {...body, 'preview_identity': canonicalSha256(body)};
  }

  Map<String, Object?> applyEvidenceReconciliation(
    Execution e,
    Map<String, Object?> preview, {
    required String id,
    required String reason,
    required Map<String, Object?> caller,
  }) {
    if (id.trim().isEmpty || reason.trim().length < 20) {
      throw StateError(
        'An audit identity and evidence-based reason are required.',
      );
    }
    Map<String, Object?>? audit;
    _update(e, (r) {
      if (Execution.reviewEvidenceIdentity(r) != preview['record_identity']) {
        throw StateError('Review or derived evidence changed; preview again.');
      }
      final successorId = preview['verification_successor'] as String?;
      if (reconciliationMovedOn(
            e,
            successor: successorId == null ? null : manager.get(successorId),
          ) !=
          null) {
        throw StateError('The project moved on; reconciliation is stale.');
      }
      final changes = preview['changes'] as Map;
      for (final k in changes.keys) {
        if (!classifiedFields.contains(k)) {
          throw StateError('Only derived classifications can be reconciled.');
        }
      }
      audit = {
        'id': id,
        'kind': 'retained_evidence_reconciliation',
        'at': DateTime.now().toUtc().toIso8601String(),
        'reason': reason.trim(),
        'caller': caller,
        'preview_identity': preview['preview_identity'],
        'previous_evidence_identity': preview['record_identity'],
        'review_at': preview['review_at'],
        'generation': preview['generation'],
        'evidence_files': preview['evidence_files'],
        'changes': changes,
        if (successorId != null) ...{
          'verification_successor': successorId,
          'successor_bindings': preview['successor_bindings'],
        },
      };
      for (final k in changes.keys) {
        r[k as String] = (changes[k] as Map)['after'];
      }
      audit!['result_identity'] = Execution.reviewEvidenceIdentity(r);
      r['evidence_reconciliations'] = [
        ...(r['evidence_reconciliations'] as List? ?? const []),
        audit,
      ];
    });
    return {
      'execution_id': e.id,
      'audit': audit,
      'launch_state': 'not_launched',
      'note':
          'No review, disposition, proposal or approval changed; normal continuation safeguards remain in force.',
    };
  }

  /// Clears only a mistaken architecture hold on a documentation correction.
  /// Called under ReviewClaims.amendReviewed's fenced lock after owner-decision checks.
  Map<String, Object?> amendDocumentationHold(
    Execution e, {
    required String expectedReviewAt,
    required String expectedIdentity,
    required String amendmentId,
    required String reason,
    required int expectedGeneration,
    required Map<String, Object?> caller,
  }) {
    final record = read(e);
    if (record == null) throw StateError('No finalized review exists.');
    final review = Map<String, Object?>.from(
          record['review'] as Map? ?? const {},
        ),
        scope = record['change_scope'] as Map? ?? const {};
    if (e.state != ExecutionState.completed ||
        manager.activeFor(e.projectId) != null ||
        manager
            .recent(e.projectId, limit: 100000)
            .any((x) => x.followsExecutionId == e.id) ||
        manager.recent(e.projectId, limit: 100000).firstOrNull?.id != e.id) {
      throw StateError(
        'The project moved on; an amended review cannot affect existing or active successors.',
      );
    }
    if (review['at'] != expectedReviewAt ||
        Execution.reviewEvidenceIdentity(record) != expectedIdentity) {
      throw StateError(
        'The exact review or evidence changed; refresh before amending.',
      );
    }
    if (review['status'] != 'needs_correction' ||
        review['acceptance_met'] != false ||
        review['architecture_concerns'] != true ||
        review['user_decision_required'] == true ||
        scope['production_changed'] != false ||
        scope['production'] != 0 ||
        scope['tools'] != 0 ||
        scope['tests'] != 0 ||
        scope['other'] != 0 ||
        (scope['docs'] as int? ?? 0) < 1 ||
        (record['verification'] as Map?)?['evidence_finalized'] != true ||
        reason.trim().length < 20 ||
        amendmentId.trim().isEmpty) {
      throw StateError(
        'Only an evidenced documentation-only correction with a mistaken architecture flag can use this amendment.',
      );
    }
    final amendment = {
      'id': amendmentId,
      'kind': 'clear_documentation_architecture_hold',
      'review_at': expectedReviewAt,
      'previous_evidence_identity': expectedIdentity,
      'previous_generation': expectedGeneration,
      'previous_review': review,
      'reason': reason.trim(),
      'at': DateTime.now().toUtc().toIso8601String(),
      'caller': caller,
    };
    _update(e, (r) {
      r['review_history'] = [
        ...(r['review_history'] as List? ?? const []),
        review,
      ];
      r['review'] = {...review, 'architecture_concerns': false};
      r['review_amendments'] = [
        ...(r['review_amendments'] as List? ?? const []),
        amendment,
      ];
    });
    return {
      'execution_id': e.id,
      'review': read(e)!['review'],
      'amendment': amendment,
    };
  }

  /// Records ChatGPT's review decision. Only bridge metadata changes.
  Map<String, Object?> setReview(
    Execution e, {
    required String status,
    String? note,
    bool? acceptanceMet,
    bool? architectureConcerns,
    bool? userDecisionRequired,
    String? decisionKind,
    String? decisionOperation,
    List<String>? decisionBlocks,
    Object? decisionSummary,
    List<String>? openIssues,
  }) {
    final ownerSummary = validateDecisionSummary(decisionSummary);
    if (!reviewStatuses.contains(status)) {
      throw ArgumentError('status must be one of ${reviewStatuses.join(', ')}');
    }
    if (read(e) == null) {
      throw StateError('Execution ${e.id} has not finished yet.');
    }
    // A corrective cycle was launched on this decision: it stays as
    // recorded (a later fix is reviewed on the corrective execution).
    final corrected = manager
        .recent(e.projectId, limit: 200)
        .where(
          (x) =>
              x.followsExecutionId == e.id &&
              const [
                'autonomous_correction',
                'experiment_correction',
              ].contains(x.launchAuthority),
        )
        .firstOrNull;
    if (corrected != null) {
      throw StateError(
        'The review of ${e.id} is final: corrective execution '
        '${corrected.id} was started on it. Review ${corrected.id} instead.',
      );
    }
    _update(e, (r) {
      if ((r['review'] as Map?)?['status'] case final s?
          when s != 'not_reviewed') {
        r['review_history'] = [
          ...((r['review_history'] as List?) ?? const []),
          r['review'],
        ];
      }
      r['review'] = {
        'status': status,
        'at': DateTime.now().toUtc().toIso8601String(),
        'by': 'ChatGPT (set_review_status)',
        if (note != null && note.trim().isNotEmpty)
          'note': redact(
            note.trim().length > 2000
                ? '${note.trim().substring(0, 2000)}…'
                : note.trim(),
          ),
        'acceptance_met': ?acceptanceMet,
        'architecture_concerns': ?architectureConcerns,
        'user_decision_required': ?userDecisionRequired,
        // What the required decision is about; its lifecycle is tracked
        // separately ([UserDecisions]) and never rewrites this review.
        if (userDecisionRequired == true) ...{
          'decision_summary': ?ownerSummary,
          'decision_kind': ?decisionKind,
          if (decisionOperation != null && decisionOperation.trim().isNotEmpty)
            'decision_operation': redact(decisionOperation.trim()),
          // The protected operations the decision gates: it blocks only
          // work that performs them (or names it as a dependency).
          if (decisionBlocks != null && decisionBlocks.isNotEmpty)
            'decision_blocks': decisionBlocks,
        },
        if (openIssues != null && openIssues.isNotEmpty)
          'open_issues': [
            for (final i in openIssues.take(20))
              redact(i.length > 300 ? '${i.substring(0, 300)}…' : i),
          ],
      };
    });
    return read(e)!;
  }

  /// Finished executions of [projectId] that ChatGPT has not reviewed yet.
  /// An execution already followed by a later one in its project is not
  /// listed: ChatGPT moved on from it (its review, if any, was not
  /// recorded), so it is no longer waiting for anyone.
  List<Map<String, Object?>> awaitingReview(String? projectId) => [
    for (final e in manager.recent(projectId, limit: 50))
      if (!isActive(e.state) && isFinishedWork(e) && !_superseded(e))
        if (read(e) case final r?)
          if ((r['review'] as Map?)?['status'] == 'not_reviewed')
            {
              'execution_id': e.id,
              'project_id': e.projectId,
              'final_state': r['final_state'],
              'finished_at': r['finished_at'],
              'changed_files': r['changed_files'],
              'errors': r['errors'],
            },
  ];

  bool _superseded(Execution e) => manager
      .recent(e.projectId, limit: 1)
      .any((x) => x.id != e.id && x.createdAt.isAfter(e.createdAt));

  void _emit(Execution e, Map<String, Object?> r) {
    if (_updates.isClosed) return;
    _updates.add({'execution_id': e.id, 'project_id': e.projectId, ...r});
  }

  void dispose() {
    _disposed = true;
    _sub?.cancel();
    _updates.close();
  }
}

/// macOS notification through `osascript` (arguments passed as argv, never
/// interpolated into the script). Uses `terminal-notifier` instead when it
/// is installed, so clicking the notification opens the dashboard.
Future<String> macNotification(
  String title,
  String message,
  NotificationClick? click,
) async {
  final tn = await Process.run('/usr/bin/which', ['terminal-notifier']);
  if (tn.exitCode == 0 && click != null) {
    final r = await Process.run((tn.stdout as String).trim(), [
      '-title',
      title,
      '-message',
      message,
      ...clickArgs(click),
      '-group',
      'ai-bridge-${click.id}',
    ]);
    if (r.exitCode == 0) return 'terminal-notifier';
  }
  final r = await Process.run('/usr/bin/osascript', [
    '-e',
    'on run argv',
    '-e',
    'display notification (item 2 of argv) with title (item 1 of argv)',
    '-e',
    'end run',
    title,
    message,
  ]);
  if (r.exitCode != 0) {
    throw StateError('osascript exited ${r.exitCode}: ${r.stderr}');
  }
  return 'macOS notification (osascript)';
}

final _safeShellText = RegExp(r'^[A-Za-z0-9 ._:,/-]*$');

/// terminal-notifier click arguments: `-open URL`, or, with a review prompt,
/// `-execute` that copies it and opens the URL. The values are validated so
/// the shell command can never be altered by their content.
List<String> clickArgs(NotificationClick c) {
  final clip = c.clipboard;
  if (clip == null ||
      !_safeShellText.hasMatch(clip) ||
      !RegExp(r'^https://[A-Za-z0-9./_:#=-]+$').hasMatch(c.url)) {
    return ['-open', c.url];
  }
  return [
    '-execute',
    "/usr/bin/printf '%s' '$clip' | /usr/bin/pbcopy; /usr/bin/open '${c.url}'",
  ];
}
