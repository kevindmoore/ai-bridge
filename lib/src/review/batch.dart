import '../state_lock.dart';
import '../state_file.dart';
import 'dart:convert';

import '../execution/execution.dart';
import '../execution/manager.dart';
import 'bridge_constants.dart';
import 'completion.dart';

/// Commands whose denial means the work reached a production deployment or
/// publication step that only the user may take. Matches command invocations
/// rather than substrings inside filenames or paths.
final _productionStep = RegExp(
  r'(^|[;&|]\s*|\b(sudo|npx|dart\s+run|flutter)\s+)(firebase\s+deploy|supabase\s+(db\s+push|functions\s+deploy|secrets\s+set)|dart\s+pub\s+publish|flutter\s+pub\s+publish|npm\s+publish|terraform\s+apply|gh\s+release\s+create|fastlane\s+(deploy|release))\b',
  caseSensitive: false,
);

/// An owner-scoped, finite set of engineering cycles for one project,
/// created only locally (`./bridge batch start`), never through MCP. While
/// a batch exists, run_claude_task enforces it: a cycle may start only
/// after ChatGPT recorded a review of the previous one, and the batch is
/// complete when its requested cycles have run. Correctable failures
/// (unresolved errors, regressions, unmet acceptance) continue with a
/// corrective cycle; only owner boundaries (architecture concerns, a
/// production or publication step) stop it. No total-time limit (removed
/// by the owner, 2026-10-27). Without a batch the
/// bridge behaves exactly as before. Nothing here starts work by itself:
/// each cycle still needs ChatGPT to call run_claude_task, which needs the
/// user to continue the conversation.
class Batch {
  Batch({
    required this.projectId,
    required this.createdAt,
    required this.maxCycles,
    required this.cycleMinutes,
  });

  final String projectId;
  final DateTime createdAt;
  final int maxCycles;
  final int cycleMinutes;
  final List<String> cycles = [];
  String status = 'active';
  String? stopReason;
  DateTime? endedAt;

  Map<String, Object?> toJson() => {
    'project_id': projectId,
    'created_at': createdAt.toIso8601String(),
    'approved_by': 'local user (./bridge batch start)',
    'max_cycles': maxCycles,
    'cycle_minutes': cycleMinutes,
    'cycles': cycles,
    'status': status,
    'stop_reason': stopReason,
    'ended_at': endedAt?.toIso8601String(),
  };

  static Batch fromJson(Map j) =>
      Batch(
          projectId: j['project_id'] as String,
          createdAt: DateTime.parse(j['created_at'] as String),
          maxCycles: j['max_cycles'] as int,
          cycleMinutes: j['cycle_minutes'] as int,
        )
        ..cycles.addAll(((j['cycles'] as List?) ?? const []).cast<String>())
        ..status = j['status'] as String? ?? 'active'
        ..stopReason = j['stop_reason'] as String?
        ..endedAt = j['ended_at'] == null
            ? null
            : DateTime.parse(j['ended_at'] as String);
}

class BatchStore {
  BatchStore(this.manager, {required this.reviewOf, required this.factsOf});

  final ExecutionManager manager;

  /// The stored completion record (review status, error counts) of an
  /// execution, or null while it has none.
  final Map<String, Object?>? Function(Execution e) reviewOf;
  final Map<String, Object?>? Function(Execution e) factsOf;

  String _path(String projectId) =>
      '${manager.config.stateDir}/batches/$projectId.json';

  Batch? read(String projectId) {
    final r = readStateJson(_path(projectId));
    if (r.missing || r.fault != null) return null;
    try {
      return Batch.fromJson(r.map!);
    } on Object {
      return null;
    }
  }

  /// Why the project's batch record cannot be trusted, or null when it is missing or readable. A damaged batch is
  /// not "no batch": that would silently drop its limits and its pending cycles, so launch is blocked on it.
  StateFault? fault(String projectId) {
    final r = readStateJson(_path(projectId));
    if (r.fault != null) return r.fault;
    if (r.ok) {
      try {
        Batch.fromJson(r.map!);
      } on Object catch (e) {
        return StateFault(
          _path(projectId),
          'corrupt',
          'not a batch record: $e',
        );
      }
    }
    return null;
  }

  /// The project's batch unless it was ended by the user.
  Batch? active(String projectId) {
    final b = read(projectId);
    return b == null || b.status == 'ended' ? null : b;
  }

  void save(Batch b) {
    guardWrite(_path(b.projectId));
    writeAtomic(
      _path(b.projectId),
      const JsonEncoder.withIndent('  ').convert(b.toJson()),
    );
  }

  Batch start(String projectId, {int maxCycles = 3, int cycleMinutes = 90}) {
    if (manager.config.project(projectId) == null) {
      throw ArgumentError('Unknown project "$projectId".');
    }
    // The number of cycles is the user's choice (no internal ceiling).
    if (maxCycles < 1) {
      throw ArgumentError('Cycles must be at least 1.');
    }
    final b = Batch(
      projectId: projectId,
      createdAt: DateTime.now().toUtc(),
      maxCycles: maxCycles,
      cycleMinutes: cycleMinutes,
    );
    save(b);
    return b;
  }

  /// A read-modify-write of the batch under its cross-process lock, applied to the stored copy (never to a copy read
  /// earlier), so concurrent changes by the server and the CLI are not lost.
  T _locked<T>(String projectId, T Function() body) =>
      StateLock.run('${_path(projectId)}.lock', body);

  void end(String projectId) => _locked(projectId, () {
    final b = read(projectId);
    if (b == null) return;
    b
      ..status = 'ended'
      ..endedAt = DateTime.now().toUtc()
      ..stopReason ??= 'Ended by the user.';
    save(b);
  });

  /// Why the next cycle may not start, or null when it may. Updates the
  /// stored batch when all approved cycles have completed.
  String? blocker(Batch b, {bool persist = true}) {
    if (b.status == 'complete' || b.status == 'ended') {
      return b.stopReason ?? 'The batch is ${b.status}.';
    }
    String? complete(String reason) {
      if (!persist) return reason;
      _locked(b.projectId, () {
        final cur = read(b.projectId) ?? b;
        if (cur.status == 'ended' || cur.status == 'complete') {
          b
            ..status = cur.status
            ..stopReason = cur.stopReason
            ..endedAt = cur.endedAt;
          return;
        }
        cur
          ..status = 'complete'
          ..stopReason = reason
          ..endedAt = DateTime.now().toUtc();
        save(cur);
        b
          ..status = cur.status
          ..stopReason = cur.stopReason
          ..endedAt = cur.endedAt;
      });
      return reason;
    }

    if (b.cycles.isEmpty) return null;
    final prev = manager.get(b.cycles.last);
    if (prev == null) return null;
    if (isActive(prev.state)) {
      return 'Cycle ${b.cycles.length} (${prev.id}) is still ${prev.lifecycle}.';
    }
    final record = reviewOf(prev);
    final review = (record?[BridgeKeys.review] as Map?) ?? const {};
    if (review[BridgeKeys.status] != ReviewStatuses.reviewed &&
        review[BridgeKeys.status] != ReviewStatuses.needsCorrection) {
      return 'ChatGPT has not reviewed cycle ${b.cycles.length} (${prev.id}). '
          'Review its evidence and record the decision with set_review_status '
          'before starting the next cycle.';
    }
    if ((record?[BridgeKeys.reviewDisposition] as Map?)?[BridgeKeys.outcome] ==
            'valid_rejected_experiment' &&
        !validRejectedExperiment(prev, record ?? const {})) {
      return 'The rejected-experiment disposition no longer matches verified evidence; review the actual defects or missing evidence before continuing.';
    }
    if (review[BridgeKeys.architectureConcerns] == true) {
      return 'ChatGPT recorded architecture concerns for ${prev.id}.';
    }
    // Unmet acceptance, unresolved errors and regressions are correctable
    // engineering: the next cycle corrects them (get_pending_handoff says
    // start_correction_cycle). They never stop the batch.
    final facts = factsOf(prev) ?? const {};
    final denied = ((facts['denied_commands'] as List?) ?? const [])
        .cast<String>();
    if (denied.any(_productionStep.hasMatch) ||
        ((facts['denials_needing_user'] as int?) ?? 0) > 0) {
      return '${prev.id} reached a production deployment or publication step '
          '(denied by policy); that step needs the user.';
    }
    if (b.cycles.length >= b.maxCycles) {
      return complete('All ${b.maxCycles} approved cycles have run.');
    }
    return null;
  }

  /// The same checks without recording a stop (for read-only status).
  String? peekBlocker(Batch b) => blocker(b, persist: false);

  void addCycle(Batch b, String executionId) => _locked(b.projectId, () {
    final cur = read(b.projectId) ?? b;
    if (!cur.cycles.contains(executionId)) cur.cycles.add(executionId);
    save(cur);
    b.cycles
      ..clear()
      ..addAll(cur.cycles);
  });

  Map<String, Object?> describe(Batch b) => {
    ...b.toJson(),
    'cycles_used': b.cycles.length,
    'note':
        'Approved locally by the user. Each cycle still needs ChatGPT to '
        'review the previous one (set_review_status) and the user to '
        'continue the ChatGPT conversation; nothing runs unattended.',
  };
}
