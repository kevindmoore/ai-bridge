import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../agents/agent_adapter.dart';
import '../claude/subscription.dart';
import '../claude/transcript.dart';
import '../config.dart';
import '../errors.dart';
import '../log.dart';
import '../projects/git.dart';
import '../projects/status.dart';
import '../review/bridge_constants.dart';
import '../review/completion.dart' show reviewEvidenceMatches;
import '../review/recovery.dart' show readCheckpoints;
import '../review/retained_capture.dart'
    show captureRetainedOutputs, releaseCapture;
import '../security/redact.dart';
import 'branch_rule.dart';
import 'execution.dart';
import 'process_group.dart';

/// Largest assignment the bridge accepts, in characters.
const maxPromptChars = 200000;

/// An identical assignment for the same project within this window is
/// treated as a duplicate (e.g. a retried tool call) unless explicitly
/// allowed.
const duplicateWindow = Duration(minutes: 30);

class _Monitor {
  _Monitor(this.summary);
  final TranscriptSummary summary;
  int offset = 0;
  String partial = '';
  Timer? timer;
  int missingTicks = 0;
  bool busy = false;
  String phase = 'claude';

  /// Checkpoint minutes already recorded (restored on re-adoption).
  final Set<int> checkpoints = {};
}

/// Elapsed minutes at which a running execution's progress is recorded in
/// `checkpoints.jsonl`; only those below its time limit apply.
const checkpointMinutes = [60, 90, 120, 150, 165];

/// Owns every Claude Code execution: admission control (one active task per
/// project, duplicate rejection), process supervision, timeouts,
/// cancellation, recovery after a bridge restart and evidence collection.
class ExecutionManager {
  ExecutionManager(
    this.config, {
    this.pollInterval = const Duration(seconds: 1),
    this.minute = const Duration(minutes: 1),
    Map<String, AgentAdapter>? adapters,
  }) : agents = AgentRegistry(stateDir: config.stateDir, adapters: adapters);

  final BridgeConfig config;
  final Duration pollInterval;
  final AgentRegistry agents;

  /// The length of one minute for time limits and checkpoints (shorter in
  /// tests).
  final Duration minute;
  final Map<String, Execution> _executions = {};
  final Map<String, String> _corruptRecords = {};
  bool _disposed = false;

  /// The user's automation control (pause/stop): why nothing may start for
  /// a project, or null. Checked synchronously when a task is accepted and
  /// again right before its process is spawned.
  String? Function(String projectId)? launchGate;

  /// The compiled `bridge_test` next to the bridge binary, when present.
  String? testToolPath = () {
    final f = File(
      '${File(Platform.resolvedExecutable).parent.path}/bridge_test',
    );
    return f.existsSync() ? f.path : null;
  }();
  final StreamController<String> _changes = StreamController.broadcast();

  /// Execution ids whose lifecycle state just changed (running,
  /// finalizing, finished), so observers can refresh immediately.
  Stream<String> get lifecycleChanges => _changes.stream;
  void _changed(Execution e) {
    if (!_changes.isClosed) _changes.add(e.id);
  }

  final Map<String, _Monitor> _monitors = {};
  final Map<String, List<Completer<void>>> _waiters = {};
  final Set<String> _finalizing = {};

  String get _execRoot => '${config.stateDir}/executions';

  Git gitFor(ProjectConfig p) =>
      Git(p.path, snapshotObjectDir: '${config.stateDir}/objects/${p.id}');

  /// Loads persisted executions and recovers any that were active when the
  /// bridge last stopped: still-running processes are re-adopted, finished
  /// ones are finalised, and vanished ones are marked failed (interrupted).
  Future<void> init() async {
    Directory(_execRoot).createSync(recursive: true);
    loadRecords();
    for (final e in _executions.values.where((e) => isActive(e.state))) {
      final project = config.project(e.projectId);
      if (project == null) {
        _markFailed(
          e,
          'Project ${e.projectId} is no longer configured.',
          interrupted: true,
        );
        continue;
      }
      if (e.host?['workspace'] != null &&
          e.host!['workspace'] != project.path) {
        e.heldReason =
            'The execution workspace changed; restore its original project path and restart to recover.';
        e.save();
        continue;
      }
      if (e.heldReason?.startsWith('The execution workspace changed;') ==
          true) {
        e.heldReason = e.state == ExecutionState.queued && e.pid == null
            ? 'Workspace restored; pending launch checks.'
            : null;
        e.save();
      }
      if (e.state == ExecutionState.finalizing) {
        // The process already ended; finish the interrupted finalization.
        log('Resuming finalization of ${e.id}.');
        _monitor(e, project);
      } else if (e.state == ExecutionState.queued &&
          e.pid == null &&
          (_launchPhase(e) == 'pending' ||
              (_launchPhase(e) == null &&
                  e.heldReason != null &&
                  !e.heldReason!.startsWith('Launch outcome is uncertain;'))) &&
          !e.cancelRequested) {
        // Held by Pause/Stop before the restart: still the owner's
        // assignment; it keeps waiting for automation to allow it.
        log('Re-holding queued execution ${e.id} after restart.');
        unawaited(_launch(e, project, resume: e.sessionMode == 'continue'));
      } else if (File(e.exitCodePath).existsSync() ||
          (e.pid != null &&
              await isWrapperAlive(e.pid!, executionDir: e.dir))) {
        log('Re-adopting execution ${e.id} (pid ${e.pid}).');
        _monitor(e, project);
      } else if (e.state == ExecutionState.queued &&
          e.pid == null &&
          !e.cancelRequested) {
        e.heldReason =
            'Launch outcome is uncertain; preserved without automatic resubmission. Reconcile the original process before any retry.';
        e.save();
      } else {
        _markFailed(
          e,
          'The bridge stopped before this execution finished and its '
          'process is gone. Logs were preserved.',
          interrupted: true,
        );
        await _collectEvidence(e, project, _Monitor(TranscriptSummary()));
      }
    }
  }

  /// Reads every execution record without adopting or changing any:
  /// for read-only tools (CLI status) next to a running bridge.
  void loadRecords() {
    final root = Directory(_execRoot);
    if (!root.existsSync()) return;
    _corruptRecords.clear();
    for (final entity in root.listSync()) {
      final meta = File('${entity.path}/meta.json');
      if (entity is! Directory || !meta.existsSync()) continue;
      try {
        final e = Execution.fromJson(
          jsonDecode(meta.readAsStringSync()) as Map<String, dynamic>,
          entity.path,
        );
        _executions[e.id] = e;
      } catch (err) {
        _corruptRecords[meta.path] = '$err';
        log('Skipping unreadable execution record ${entity.path}: $err');
      }
    }
  }

  /// Unreadable execution `meta.json` files detected on disk. A corrupt
  /// execution record is never silently ignored: launches hold until the
  /// damaged record is restored or removed.
  Map<String, String> get corruptRecords => Map.unmodifiable(_corruptRecords);

  String? corruptRecordFault() {
    if (_corruptRecords.isEmpty) return null;
    final first = _corruptRecords.entries.first;
    return 'Execution record ${first.key} is corrupt (${first.value}); restore the damaged file before starting new work.';
  }

  Execution? get(String id) => _executions[id];

  /// Verifies that the selected execution agent (`claude`, `agy`, ...) for
  /// [projectId] is available, enforces unattended permissions, and uses
  /// local subscription/account authentication with no paid API key.
  Future<AuthVerification> preflight(
    String projectId, {
    String? agent,
    String? model,
    String? effort,
  }) async {
    final project = config.project(projectId);
    if (project == null) {
      return AuthVerification(ok: false, reason: 'Unknown project $projectId.');
    }
    final ResolvedAgentConfig resolved;
    final AgentAdapter adapter;
    try {
      resolved = agents.resolve(
        project,
        agentOverride: agent,
        modelOverride: model,
        effortOverride: effort,
      );
      adapter = agents.adapterFor(resolved.agent);
    } on ToolError catch (e) {
      return AuthVerification(ok: false, reason: e.message);
    }
    final v = await adapter.preflight(
      project,
      model: resolved.model,
      effort: resolved.effort,
    );
    log(
      'Agent preflight (${adapter.id}) for ${project.id}: '
      '${v.ok ? 'ok' : 'REFUSED'} — ${v.reason}',
    );
    return v;
  }

  Execution? activeFor(String projectId) {
    for (final e in _executions.values) {
      if (e.projectId == projectId && isActive(e.state)) return e;
    }
    return null;
  }

  List<Execution> recent(String? projectId, {int? limit = 10}) {
    final list =
        _executions.values
            .where((e) => projectId == null || e.projectId == projectId)
            .toList()
          ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return limit == null ? list : list.take(limit).toList();
  }

  TranscriptSummary? liveSummary(String id) => _monitors[id]?.summary;
  String? phase(String id) => _monitors[id]?.phase;

  String? lastSessionId(String projectId, {String? agent}) {
    final f = File('${config.stateDir}/projects/$projectId.json');
    if (!f.existsSync()) return null;
    try {
      final raw = jsonDecode(f.readAsStringSync()) as Map;
      final project = config.project(projectId);
      final targetAgent =
          agent ??
          (project == null
              ? AgentIds.claude
              : agents.settings.read(project).agent);
      final byAgent = raw['sessions_by_agent'];
      if (byAgent is Map && byAgent[targetAgent] is String) {
        return byAgent[targetAgent] as String;
      }
      if (targetAgent == AgentIds.claude) {
        return raw['last_session_id'] as String?;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  void _saveSession(
    String projectId,
    String sessionId, {
    String agent = AgentIds.claude,
  }) {
    final f = File('${config.stateDir}/projects/$projectId.json');
    f.parent.createSync(recursive: true);
    Map<String, Object?> existing = {};
    if (f.existsSync()) {
      try {
        existing = Map<String, Object?>.from(
          jsonDecode(f.readAsStringSync()) as Map,
        );
      } catch (_) {}
    }
    final byAgent = Map<String, Object?>.from(
      (existing['sessions_by_agent'] as Map?) ?? const {},
    )..[agent] = sessionId;
    f.writeAsStringSync(
      jsonEncode({
        ...existing,
        if (agent == AgentIds.claude) 'last_session_id': sessionId,
        'sessions_by_agent': byAgent,
        'updated_at': DateTime.now().toUtc().toIso8601String(),
      }),
    );
  }

  /// Admits and launches a task. Returns as soon as the execution record
  /// exists; the snapshot and agent launch continue in the background.
  Execution start(
    String projectId,
    String prompt, {
    String sessionMode = 'continue',
    bool allowRepeat = false,
    int? maxMinutes,
    String? follows,
    String? objective,
    String? confirmedBranch,
    String? acceptanceCriteria,
    String? batchCycle,
    String launchAuthority = 'manual',
    Map<String, Object?>? continuation,
    int? milestoneNumber,
    String? milestoneName,
    int? correctionAttempt,
    String? agent,
    String? requestedModel,
    String? effort,
    bool simpleGovernance = false,
    String? promptSuffix,
  }) {
    final project = config.project(projectId);
    if (project == null) {
      throw ToolError(
        'Unknown project "$projectId".',
        data: {'projects': config.projects.map((p) => p.id).toList()},
      );
    }
    final gate = launchGate?.call(projectId) ?? corruptRecordFault();
    if (gate != null) throw ToolError('$gate No task was started.');
    final trimmed = prompt.trim();
    if (trimmed.isEmpty) throw ToolError('The assignment is empty.');
    if (trimmed.length > maxPromptChars) {
      throw ToolError(
        'The assignment is ${trimmed.length} characters; the '
        'limit is $maxPromptChars.',
      );
    }
    if (sessionMode != 'continue' && sessionMode != 'new') {
      throw ToolError('session must be "continue" or "new".');
    }
    // Simple governance skips the branch policy; the predecessor is recorded but not enforced.
    final wrongBranch = simpleGovernance ? null : _branchViolationSync(project);
    if (wrongBranch != null) {
      throw ToolError('$wrongBranch No task was started.');
    }
    final active = activeFor(projectId);
    if (active != null) {
      throw ToolError(
        'Project "$projectId" already has an active execution '
        '(${active.id}, ${active.state.name}). Only one task may run per '
        'project; check it with get_task_result or stop it with '
        'stop_claude_task.',
        data: {'active_execution_id': active.id},
      );
    }
    if (follows != null && !simpleGovernance) {
      final prev = _executions[follows];
      if (prev == null || prev.projectId != projectId) {
        throw ToolError(
          'follows_execution_id "$follows" is not an execution of $projectId.',
        );
      }
      if (isActive(prev.state)) {
        throw ToolError(
          '$follows is still ${prev.lifecycle}; review it first.',
        );
      }
      // Idempotent continuation: a retried or repeated "start the next
      // cycle" never launches a second execution.
      // An abandoned launch (cancelled while queued, or failed before any process started) did no work and
      // does not occupy the single successor slot, so an interrupted launch can be recovered by launching again.
      final dup = _executions.values
          .where(
            (x) =>
                x.followsExecutionId == follows &&
                (isActive(x.state) ||
                    x.startedAt != null ||
                    x.pid != null ||
                    x.processEndedAt != null),
          )
          .firstOrNull;
      if (dup != null) {
        throw ToolError(
          'The next cycle after $follows was already started as ${dup.id} '
          '(${dup.lifecycle}). No new task was started.',
          data: {'existing_execution_id': dup.id},
        );
      }
    }
    // A held task has no process and holds no slot: a paused project must
    // not starve the others.
    final running = _executions.values
        .where((e) => isActive(e.state) && e.heldReason == null)
        .length;
    if (running >= config.maxConcurrentTasks) {
      throw ToolError(
        'The bridge is already running $running task(s), its '
        'configured maximum.',
      );
    }
    final hash = sha256.convert(utf8.encode(trimmed)).toString();
    if (!allowRepeat) {
      final now = DateTime.now().toUtc();
      for (final e in _executions.values) {
        if (e.projectId == projectId &&
            e.promptSha256 == hash &&
            now.difference(e.createdAt) < duplicateWindow) {
          throw ToolError(
            'This exact assignment was already submitted as ${e.id} '
            '(${e.state.name}) ${now.difference(e.createdAt).inMinutes} '
            'minute(s) ago. Use get_task_result for it, or resubmit with '
            'allow_repeat=true if a second run is really intended.',
            data: {'existing_execution_id': e.id},
          );
        }
      }
    }

    final resolved = agents.resolve(
      project,
      agentOverride: agent,
      modelOverride: requestedModel,
      effortOverride: effort,
    );
    final adapter = agents.adapterFor(resolved.agent);
    final maxDuration = adapter.maxDurationMinutes(project);
    final now = DateTime.now().toUtc();
    final id = _newId(now);
    final dir = Directory('$_execRoot/$id')..createSync(recursive: true);
    final e =
        Execution(
            id: id,
            projectId: projectId,
            dir: dir.path,
            createdAt: now,
            promptSha256: hash,
            promptChars: trimmed.length,
            sessionMode: sessionMode,
          )
          ..agent = resolved.agent
          ..requestedModel = resolved.model
          ..reportedModel = adapter.reportsActualModel
              ? null
              : AgentIds.unverifiedModel
          ..effort = resolved.effort
          ..host = {
            ...Execution.currentHost(project.path),
            'confirmed_branch': ?confirmedBranch,
          }
          ..followsExecutionId = follows
          ..objective = objective
          ..acceptanceCriteria = acceptanceCriteria
          ..batchCycle = batchCycle
          ..launchAuthority = launchAuthority
          ..continuation = continuation
          ..milestoneNumber = milestoneNumber
          ..milestoneName = milestoneName
          ..correctionAttempt = correctionAttempt
          ..deadlineMinutes = maxMinutes == null
              ? maxDuration
              : min(maxMinutes, maxDuration);
    // The suffix reaches the agent but is not part of the repeat-check hash.
    File(e.promptPath).writeAsStringSync(promptSuffix == null ? trimmed : '$trimmed\n$promptSuffix');
    _writeLaunchPhase(e, 'pending');
    // Simple governance admits a run while the checkout is off its branch rule; it is held from the first moment,
    // so no tool ever reports it as launched or running (2026-11-24). The launch loop keeps the same reason.
    if (simpleGovernance) {
      if (_branchViolationSync(project) case final off?) e.heldReason = 'Not started: $off';
    }
    e.save();
    _executions[id] = e;
    _changed(e); // Visible as "queued" (or "held") before the snapshot finishes.
    unawaited(_launch(e, project, resume: sessionMode == 'continue'));
    return e;
  }

  /// The branch policy check at admission (a synchronous, local `git`
  /// call); null when allowed or when no policy is configured.
  String? _branchViolationSync(ProjectConfig project) {
    if (!project.hasBranchPolicy) return null;
    String? branch;
    try {
      final r = Process.runSync('git', [
        'rev-parse',
        '--abbrev-ref',
        'HEAD',
      ], workingDirectory: project.path);
      if (r.exitCode == 0) branch = (r.stdout as String).trim();
    } on ProcessException {
      branch = null;
    }
    return project.branchViolation(branch);
  }

  /// An approved proposal retains its exact target/settings even while
  /// queued or re-adopted after restart. A mismatch holds recoverably.
  String? _proposalBlock(Execution e, ProjectConfig project) {
    if (e.host?['workspace'] != null && e.host!['workspace'] != project.path) {
      return 'The queued execution workspace changed; restore its original project path or cancel and propose again.';
    }
    final confirmedBranch = e.host?['confirmed_branch'];
    if (confirmedBranch != null) {
      final current = Process.runSync('git', [
        'rev-parse',
        '--abbrev-ref',
        'HEAD',
      ], workingDirectory: project.path);
      if (current.exitCode != 0 ||
          current.stdout.toString().trim() != confirmedBranch) {
        return 'The confirmed branch changed; restore $confirmedBranch or cancel and review the project target again.';
      }
    }
    final effort = e.continuation?['development_effort'] as Map?;
    if (effort != null) {
      try {
        final settings =
            jsonDecode(
                  File(
                    '${config.stateDir}/autonomy/${e.projectId}.json',
                  ).readAsStringSync(),
                )
                as Map;
        if (settings['enabled'] != true ||
            (settings['development_effort'] as Map?)?['id'] != effort['id'] ||
            Directory(project.path).resolveSymbolicLinksSync() !=
                effort['workspace']) {
          return 'The owner-authorized development effort changed; retain this queued execution until its scope is reviewed.';
        }
      } catch (_) {
        return 'The development effort cannot be verified; no process was launched.';
      }
    }
    final proposal = e.continuation?[BridgeKeys.proposal] as Map?;
    if (proposal == null) return null;
    if (e.followsExecutionId != null) {
      final predecessor = get(e.followsExecutionId!);
      try {
        final record =
            jsonDecode(
                  File(
                    '${predecessor!.dir}/completion.json',
                  ).readAsStringSync(),
                )
                as Map<String, dynamic>;
        if (readEvidence(predecessor) == null ||
            !File(predecessor.diffPath).existsSync() ||
            !File(predecessor.stdoutPath).existsSync()) {
          return 'The queued predecessor evidence is unavailable; launch intent is held until it can be verified.';
        }
        final expectedReview =
            proposal[BridgeKeys.reviewAt] ??
            (e.continuation?[BridgeKeys.predecessorReview]
                as Map?)?[BridgeKeys.at];
        final isRedirection =
            proposal['is_redirection'] == true ||
            e.continuation?['is_redirection'] == true ||
            e.continuation?['owner_authorization'] != null;
        if (expectedReview == null ||
            (record[BridgeKeys.review] as Map?)?[BridgeKeys.at] !=
                expectedReview ||
            !reviewEvidenceMatches(
              predecessor,
              record,
              proposal['review_evidence_identity'],
            )) {
          return 'The predecessor review or its verified evidence changed; this queued proposal is held for a fresh review of its scope.';
        }
        // The same conflict rule the continuation policy launched it under (`Autonomy.evidenceConflict`): new unresolved
        // errors or regressions outside the verified baseline. Failed checks the accepted review saw are bound by the
        // evidence identity above, so they hold only when they changed, never forever.
        if (!isRedirection &&
            (proposal[BridgeKeys.continuationKind] ?? e.continuation?['kind']) !=
                ContinuationKinds.correction &&
            ((record[BridgeKeys.unresolvedNew] as int? ?? 0) != 0 ||
                (record[BridgeKeys.newRegressions] as int? ?? 0) != 0)) {
          return 'The predecessor\'s verified evidence shows new unresolved errors or regressions its accepted review does not cover; this queued proposal is held for a correction.';
        }
      } catch (_) {
        return 'The queued predecessor review cannot be verified; evidence and launch intent remain preserved.';
      }
    }
    if (project.path != proposal[BridgeKeys.workspace]) {
      return 'The approved proposal workspace changed; restore its configuration or cancel and propose again.';
    }
    final expectedAgent =
        (proposal[BridgeKeys.agent] as String?) ?? AgentIds.claude;
    final currentDefaults = agents.resolve(
      project,
      agentOverride: proposal['agent_override'] as String?,
      modelOverride: proposal['model_override'] as String?,
      effortOverride: proposal['effort_override'] as String?,
    );
    if (e.agent != expectedAgent || currentDefaults.agent != expectedAgent) {
      return 'The approved proposal agent changed; restore its configuration or cancel and propose again.';
    }
    if (e.requestedModel != proposal[BridgeKeys.model] ||
        currentDefaults.model != proposal[BridgeKeys.model] ||
        e.effort != proposal[BridgeKeys.effort] ||
        currentDefaults.effort != proposal[BridgeKeys.effort]) {
      return 'The approved proposal model or effort changed; restore its configuration or cancel and propose again.';
    }
    final r = Process.runSync('git', [
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ], workingDirectory: project.path);
    final now = r.stdout.toString().trim();
    // A proposal recorded while the checkout was off the configured branch never pins that branch: the project's
    // branch rule wins, so an allowed branch satisfies it (2026-11-24).
    final recordedOffPolicy = project.hasBranchPolicy &&
        project.branchViolation('${proposal[BridgeKeys.branch]}') != null &&
        project.branchViolation(now) == null;
    if (r.exitCode != 0 ||
        (now != proposal[BridgeKeys.branch] && !recordedOffPolicy)) {
      return 'The approved proposal branch changed; restore ${proposal[BridgeKeys.branch]} or cancel and propose again.';
    }
    return null;
  }

  String? _launchPhase(Execution e) {
    final f = File('${e.dir}/launch_intent.json');
    if (!f.existsSync()) return null;
    try {
      final phase = (jsonDecode(f.readAsStringSync()) as Map)['phase'];
      return const ['pending', 'spawning'].contains(phase)
          ? phase as String
          : 'uncertain';
    } catch (_) {
      return 'uncertain';
    }
  }

  void _writeLaunchPhase(Execution e, String phase) {
    final f = File('${e.dir}/launch_intent.json');
    File(
      '${f.path}.tmp',
    ).writeAsStringSync(jsonEncode({'phase': phase}), flush: true);
    File('${f.path}.tmp').renameSync(f.path);
  }

  Future<void> _launch(
    Execution e,
    ProjectConfig project, {
    required bool resume,
  }) async {
    try {
      if (_disposed) return;
      if (e.host?['workspace'] != null &&
          e.host!['workspace'] != project.path) {
        e.heldReason =
            'The execution workspace changed; restore its original project path and restart to recover.';
        e.save();
        return;
      }
      final git = gitFor(project);
      if (e.beforeTree == null && await git.isRepository()) {
        e.beforeHead = await git.headCommit();
        e.beforeTree = await git.snapshotTree();
      }
      if (_disposed) return;
      e.statusShaBefore ??= StatusSnapshot.read(project).sha256;
      if (e.cancelRequested) {
        _finish(e, ExecutionState.cancelled, null);
        return;
      }
      // Fail closed: verify the subscription/account login in the exact child
      // environment before anything is launched.
      final auth = await preflight(
        project.id,
        agent: e.agent,
        model: e.requestedModel,
        effort: e.effort,
      );
      if (_disposed) return;
      e.auth = auth.toJson();
      if (!auth.ok) {
        _markFailed(
          e,
          'Blocked by the subscription-only policy before launch: '
          '${auth.reason} Nothing was run and nothing was billed.',
        );
        return;
      }
      // Last check before anything runs (the awaits above may have let a
      // Stop or Pause in): no process is ever spawned after either. A
      // paused or stopped project, or a worktree off its configured
      // branch, HOLDS the queued assignment (still queued, provenance
      // kept, never failed or cancelled) until the condition clears and
      // the owner resumes, or the owner cancels it explicitly.
      while (true) {
        while (true) {
          if (_disposed) return;
          // The branch rule is checked before the proposal's own recorded branch, so a held run names the
          // configured branch the owner must restore (2026-11-24).
          var block = launchGate?.call(project.id);
          if (block == null && project.hasBranchPolicy) {
            block = project.branchViolation(
              await gitFor(project).currentBranch(),
            );
          }
          block ??= _proposalBlock(e, project);
          if (_disposed) return;
          if (block == null || e.cancelRequested) break;
          if (e.heldReason != 'Not started: $block') {
            e.heldReason = 'Not started: $block';
            e.save();
            _changed(e);
          }
          // Woken by Resume/Stop/cancel, and re-checked every [holdRecheck] on its own: a cause the owner fixes
          // outside the Bridge (switching the checkout back, for one) lets the held run start by itself.
          final c = _holds.putIfAbsent(e.id, Completer<void>.new);
          await c.future.timeout(holdRecheck, onTimeout: () {});
          _holds.remove(e.id);
        }
        if (e.heldReason != null) {
          // The baseline predates the hold: retake it so the evidence shows
          // only this execution's changes, not edits made while it waited.
          e.heldReason = null;
          final git = gitFor(project);
          if (await git.isRepository()) {
            e.beforeHead = await git.headCommit();
            e.beforeTree = await git.snapshotTree();
          }
          if (_disposed) return;
          e.statusShaBefore = StatusSnapshot.read(project).sha256;
          e.save();
        }
        if (e.cancelRequested) {
          _finish(e, ExecutionState.cancelled, null);
          return;
        }
        // Pause/Stop may have landed during the awaits above; with no await
        // between this check and the spawn, none can land after it.
        if (launchGate?.call(project.id) == null &&
            _branchViolationSync(project) == null &&
            _proposalBlock(e, project) == null) {
          break;
        }
      }
      // The branch and HEAD the run starts from (2026-11-24): the end-of-run branch check compares against them.
      if (await git.isRepository()) {
        final at = await checkoutState(project.path);
        e.launchGit = {'branch': at.branch, 'head': at.head, 'at': DateTime.now().toUtc().toIso8601String()};
      }
      if (_disposed) return;
      final resumeId = resume
          ? lastSessionId(project.id, agent: e.agent)
          : null;
      e.resumedSessionId = resumeId;
      final adapter = agents.adapterFor(e.agent);
      final promptText = File(e.promptPath).readAsStringSync();
      final invocation = adapter.buildInvocation(
        project,
        executionId: e.id,
        prompt: promptText,
        promptPath: e.promptPath,
        stateDir: config.stateDir,
        resumeSessionId: resumeId,
        testTool: project.changeAwareTesting ? testToolPath : null,
        autonomous:
            e.launchAuthority.startsWith('autonomous') ||
            e.launchAuthority.startsWith('experiment'),
        continuation: e.continuation,
        timeLimitMinutes: e.deadlineMinutes,
        model: e.requestedModel,
        effort: e.effort,
      );
      if (_disposed) return;
      _writeLaunchPhase(e, 'spawning');
      // Per-run scratch folder: TMPDIR/TMP/TEMP point into the execution's
      // own folder, and the Bridge deletes it when the run is final.
      Directory(e.scratchDir).createSync(recursive: true);
      final launched = await launchDetached(
        executable: invocation.executable,
        // The recorded assignment (prompt.txt, hash-verified elsewhere) is
        // never changed: the scratch-folder note rides in the system prompt.
        args: withScratchClean(
          withBranchRule(
            withScratchNote(invocation.arguments, runScratchNote(e.scratchDir, cleanTool: testToolPath)),
            project,
          ),
          testToolPath,
        ),
        workingDirectory: project.path,
        environment: {
          ...invocation.environment,
          'TMPDIR': e.scratchDir,
          'TMP': e.scratchDir,
          'TEMP': e.scratchDir,
        },
        stdinPath: invocation.stdinPath,
        stdoutPath: e.stdoutPath,
        stderrPath: e.stderrPath,
        exitCodePath: e.exitCodePath,
      );
      e
        ..pid = launched.pid
        ..pgid = launched.pgid
        ..state = ExecutionState.running
        ..startedAt ??= DateTime.now().toUtc()
        ..host ??= Execution.currentHost(project.path);
      e.save();
      _changed(e);
      log(
        'Execution ${e.id} started for ${project.id} (pid ${e.pid}'
        '${resumeId != null ? ', resuming session' : ''}).',
      );
      _monitor(e, project);
      // A stop that arrived while the process was being spawned.
      if (e.cancelRequested) unawaited(_terminateAndFinalize(e));
    } catch (err) {
      _markFailed(e, 'Failed to start Claude Code: ${redact('$err')}');
      _notify(e.id);
    }
  }

  void _monitor(Execution e, ProjectConfig project) {
    final m = _Monitor(
      TranscriptSummary(extraTestPatterns: project.testCommandPatterns),
    );
    m.checkpoints.addAll([
      for (final c in readCheckpoints(e.dir))
        if (c['minute'] is int) c['minute'] as int,
    ]);
    _monitors[e.id] = m;
    m.timer = Timer.periodic(pollInterval, (_) => _tick(e, project, m));
    _keepAwake(e);
  }

  /// Prevents idle system sleep while Claude Code runs (`caffeinate -i -w`
  /// exits by itself with the process). The display may still sleep; a
  /// closed lid on battery still sleeps, and detection resumes on wake.
  void _keepAwake(Execution e) {
    final pid = e.pid;
    if (!config.keepAwake || pid == null || !Platform.isMacOS) return;
    if (!File('/usr/bin/caffeinate').existsSync()) return;
    unawaited(() async {
      try {
        final existing = await Process.run('/usr/bin/pgrep', [
          '-f',
          'caffeinate -i -w $pid\$',
        ]);
        if (existing.exitCode == 0) return; // Already held (re-adoption).
        await Process.start('/usr/bin/caffeinate', [
          '-i',
          '-w',
          '$pid',
        ], mode: ProcessStartMode.detached);
      } catch (err) {
        log('Could not keep the Mac awake for ${e.id}: $err');
      }
    }());
  }

  Future<void> _tick(Execution e, ProjectConfig project, _Monitor m) async {
    if (m.busy) return;
    m.busy = true;
    try {
      _readNew(e, m);
      try {
        captureRetainedOutputs(e, project.path);
      } catch (err) {
        log('Retained output capture for ${e.id} failed: $err');
      }
      if (m.summary.initSeen &&
          !initApiKeySourceAllowed(m.summary.apiKeySource) &&
          !e.cancelRequested) {
        // Runtime guard: Claude Code reported an API key anyway. Stop it
        // before it does more work.
        log(
          'Execution ${e.id} started with API key source '
          '${m.summary.apiKeySource}; stopping (subscription-only policy).',
        );
        e
          ..auth = {...?e.auth, 'init_api_key_source': m.summary.apiKeySource}
          ..error =
              'Stopped by the subscription-only policy: Claude Code reported '
              'API key source "${m.summary.apiKeySource}" at start.';
        e.save();
        await _terminate(e);
        await _finalize(e, project, m);
        return;
      }
      if (m.summary.initSeen &&
          e.auth?['init_api_key_source'] == null &&
          e.auth?['init_checked'] != true) {
        e.auth = {
          ...?e.auth,
          'init_api_key_source': m.summary.apiKeySource,
          'init_checked': true,
        };
        e.save();
      }
      if (m.summary.sessionId != null && e.sessionId != m.summary.sessionId) {
        e.sessionId = m.summary.sessionId;
        e.save();
      }
      if (m.summary.initSeen && e.reportedModel != m.summary.reportedModel) {
        e.reportedModel = m.summary.reportedModel;
        e.save();
      }
      final exitFile = File(e.exitCodePath);
      if (exitFile.existsSync()) {
        e.exitCode = int.tryParse(exitFile.readAsStringSync().trim());
        await _finalize(e, project, m);
        return;
      }
      final started = e.startedAt;
      if (started != null) {
        final elapsed = DateTime.now().toUtc().difference(started);
        for (final at in checkpointMinutes) {
          if (at < e.deadlineMinutes &&
              elapsed >= minute * at &&
              m.checkpoints.add(at)) {
            await _checkpoint(e, project, m, at);
          }
        }
      }
      if (started != null &&
          DateTime.now().toUtc().difference(started) >
              minute * e.deadlineMinutes &&
          !e.timedOut) {
        log(
          'Execution ${e.id} exceeded ${e.deadlineMinutes} minutes; stopping.',
        );
        e.timedOut = true;
        e.save();
        // The partial work as it stood when the limit was reached.
        await _checkpoint(
          e,
          project,
          m,
          e.deadlineMinutes,
          reason: 'time_limit',
        );
        await _terminate(e);
        await _finalize(e, project, m);
        return;
      }
      if (e.pid != null &&
          !e.cancelRequested &&
          !await isWrapperAlive(e.pid!, executionDir: e.dir)) {
        // Allow a couple of ticks for the exit-code file to land.
        if (++m.missingTicks >= 3) {
          e.error ??=
              'Claude Code process exited without recording a status '
              '(killed externally?).';
          e.interrupted = true;
          await _finalize(e, project, m);
        }
      }
    } catch (err, st) {
      log('Monitor error for ${e.id}: $err\n$st');
    } finally {
      m.busy = false;
    }
  }

  /// Records progress so far (`checkpoints.jsonl`): activity counts, the
  /// files edited, the latest test outcomes and a snapshot of the working
  /// tree, so a timeout or interruption keeps verifiable partial results.
  Future<void> _checkpoint(
    Execution e,
    ProjectConfig project,
    _Monitor m,
    int minute, {
    String reason = 'progress',
  }) async {
    try {
      final s = m.summary;
      final root = '${project.path}/';
      final edited = [
        for (final f in s.filesEdited)
          f.startsWith(root) ? f.substring(root.length) : f,
      ]..sort();
      final tests = s.testCommands;
      String? tree;
      try {
        tree = await gitFor(project).snapshotTree();
      } catch (_) {}
      final entry = {
        'minute': minute,
        'reason': reason,
        'at': DateTime.now().toUtc().toIso8601String(),
        'time_limit_minutes': e.deadlineMinutes,
        'tool_calls': s.toolCalls,
        'files_edited_count': edited.length,
        'files_edited': edited.take(50).toList(),
        'test_commands': tests.length,
        'last_tests': [
          for (final t in tests.reversed.take(3))
            t.toJson()..remove('output_tail'),
        ],
        'recent_activity': s.recentActivity.reversed.take(3).toList(),
        'working_tree': ?tree,
      };
      File('${e.dir}/checkpoints.jsonl').writeAsStringSync(
        '${jsonEncode(entry)}\n',
        mode: FileMode.append,
        flush: true,
      );
      log(
        'Checkpoint for ${e.id} at $minute min ($reason): ${s.toolCalls} tool '
        'call(s), ${edited.length} file(s) edited, ${tests.length} test '
        'command(s).',
      );
    } catch (err) {
      log('Could not record a checkpoint for ${e.id}: $err');
    }
  }

  void _readNew(Execution e, _Monitor m) {
    final f = File(e.stdoutPath);
    if (!f.existsSync()) return;
    final length = f.lengthSync();
    if (length <= m.offset) return;
    final raf = f.openSync();
    try {
      raf.setPositionSync(m.offset);
      final bytes = raf.readSync(length - m.offset);
      m.offset = length;
      final text = m.partial + utf8.decode(bytes, allowMalformed: true);
      final lines = text.split('\n');
      m.partial = lines.removeLast();
      for (final line in lines) {
        m.summary.addLine(line);
      }
    } finally {
      raf.closeSync();
    }
  }

  Future<void> _finalize(Execution e, ProjectConfig project, _Monitor m) async {
    if (!_finalizing.add(e.id)) return;
    m.timer?.cancel();
    try {
      _readNew(e, m);
      try {
        captureRetainedOutputs(e, project.path);
      } catch (_) {}
      releaseCapture(e.id);
      if (m.partial.isNotEmpty) {
        m.summary.addLine(m.partial);
        m.partial = '';
      }
      final stderr = _readTail(e.stderrPath, 4000);
      if (!e.cancelRequested &&
          !e.timedOut &&
          !e.resumeFallback &&
          e.resumedSessionId != null &&
          e.exitCode != 0 &&
          (stderr.contains('No conversation found') ||
              (stderr.contains('Conversation ') &&
                  stderr.contains(' not found')))) {
        log(
          'Session ${e.resumedSessionId} could not be resumed; '
          'starting a fresh session for ${e.id}.',
        );
        e.resumeFallback = true;
        for (final p in [e.stdoutPath, e.stderrPath, e.exitCodePath]) {
          final f = File(p);
          if (f.existsSync()) f.renameSync('$p.resume_failed');
        }
        _monitors.remove(e.id);
        await _launch(e, project, resume: false);
        return;
      }

      // Evidence collection can take a while; report it honestly instead of
      // "running" (the process is gone) or "completed" (not yet verified).
      e.processEndedAt ??= DateTime.now().toUtc();
      e.reportedModel = m.summary.model ?? e.reportedModel ?? AgentIds.unverifiedModel;
      e.state = ExecutionState.finalizing;
      e.save();
      _changed(e);
      final result = m.summary.result;
      final claudeOk =
          e.exitCode == 0 &&
          result != null &&
          result['is_error'] != true &&
          result['subtype'] == 'success';
      if (!e.cancelRequested && !e.timedOut && m.summary.sessionId != null) {
        _saveSession(project.id, m.summary.sessionId!, agent: e.agent);
      }
      final runVerify = !e.cancelRequested && !e.timedOut;
      m.phase = runVerify && project.verifyCommands.isNotEmpty
          ? 'verifying'
          : 'collecting_evidence';
      await _collectEvidence(e, project, m, runVerify: runVerify);
      // The branch rule at the end of the run (2026-11-24): back to the allowed branch when safe, else recorded.
      try {
        e.branchCheck = await returnToAllowedBranch(project, e);
        if (e.branchCheck != null && e.branchCheck!['state'] != 'on_allowed_branch') {
          log('Branch check for ${e.id}: ${e.branchCheck!['state']} (${e.branchCheck!['reason'] ?? e.branchCheck!['note']}).');
        }
      } catch (err) {
        e.branchCheck = {'state': 'finished_on_wrong_branch', 'reason': 'The branch check failed: ${redact('$err')}', 'next_actor': 'owner'};
      }

      final ExecutionState state;
      if (e.cancelRequested) {
        state = ExecutionState.cancelled;
      } else if (e.timedOut) {
        state = ExecutionState.failed;
        e.error =
            'Timed out after ${e.deadlineMinutes} minutes; the process '
            'tree was terminated.';
      } else if (claudeOk) {
        state = ExecutionState.completed;
      } else {
        state = ExecutionState.failed;
        e.error ??= result == null
            ? 'Claude Code exited with code ${e.exitCode} without a result. '
                  'stderr: ${stderr.isEmpty ? '(empty)' : _clip(redact(stderr), 600)}'
            : 'Claude Code reported ${result['subtype']}'
                  '${result['is_error'] == true ? ' (is_error)' : ''}, exit code '
                  '${e.exitCode}.';
      }
      _finish(e, state, null);
    } finally {
      // A resume fallback installs a new monitor; leave that one in place.
      if (identical(_monitors[e.id], m)) _monitors.remove(e.id);
      _finalizing.remove(e.id);
    }
  }

  void _finish(Execution e, ExecutionState state, String? error) {
    e
      ..state = state
      ..error = error ?? e.error
      ..finishedAt = DateTime.now().toUtc();
    e.save();
    removeRunScratch(e);
    log(
      'Execution ${e.id} finished: ${state.name}'
      '${e.error != null ? ' — ${e.error}' : ''}.',
    );
    _notify(e.id);
    _changed(e);
  }

  void _markFailed(Execution e, String error, {bool interrupted = false}) {
    e.interrupted = interrupted;
    _finish(e, ExecutionState.failed, error);
  }

  void _notify(String id) {
    for (final c in _waiters.remove(id) ?? const <Completer<void>>[]) {
      if (!c.isCompleted) c.complete();
    }
  }

  /// Waits until [id] leaves the active states or [timeout] elapses.
  Future<void> waitFor(String id, Duration timeout) async {
    final e = _executions[id];
    if (e == null || !isActive(e.state) || timeout <= Duration.zero) return;
    final c = Completer<void>();
    _waiters.putIfAbsent(id, () => []).add(c);
    await c.future.timeout(timeout, onTimeout: () {});
  }

  /// Stops an active execution and its whole process tree. Logs, the raw
  /// stream and partial evidence are preserved.
  final Map<String, Future<Execution>> _stopping = {};

  Future<Execution> stop(
    String id, {
    Map<String, Object?>? cancellation,
  }) async {
    final pending = _stopping[id];
    if (pending != null) return pending;
    final operation = _stopExecution(id, cancellation: cancellation);
    _stopping[id] = operation;
    try {
      return await operation;
    } finally {
      if (identical(_stopping[id], operation)) _stopping.remove(id);
    }
  }

  Future<Execution> _stopExecution(
    String id, {
    Map<String, Object?>? cancellation,
  }) async {
    final e = _executions[id];
    if (e == null) throw ToolError('Unknown execution "$id".');
    if (!isActive(e.state)) return e;
    e.cancelRequested = true;
    if (cancellation != null) e.cancellation ??= cancellation;
    e.save();
    if (e.pid == null &&
        e.heldReason?.startsWith('The execution workspace changed;') == true) {
      _finish(e, ExecutionState.cancelled, null);
      return e;
    }
    final hold = _holds[e.id];
    if (hold != null && !hold.isCompleted) {
      hold.complete(); // Cancelled, not run.
    }
    log('Stopping execution ${e.id}.');
    if (e.pid != null) await _terminateAndFinalize(e);
    // A queued task (still snapshotting) is finished by _launch; one whose process is being spawned right now is
    // terminated by _launch the moment the pid exists (see the cancel check after launchDetached).
    await waitFor(id, const Duration(seconds: 30));
    return e;
  }

  /// Ends a spawned process and records the cancellation. Called by the owner's stop and by `_launch` when a stop
  /// arrived during the spawn. It must not go through [stop]: that call is de-duplicated against the stop that is
  /// still waiting for this very spawn to finish, which would leave the process running and the stop waiting.
  Future<void> _terminateAndFinalize(Execution e) async {
    final survivors = await _terminate(e);
    if (survivors.isNotEmpty) {
      e.error = 'Processes still alive after SIGKILL: ${survivors.join(', ')}';
    }
    final m = _monitors[e.id];
    final project = config.project(e.projectId);
    if (m != null && project != null) {
      e.exitCode ??= int.tryParse(_readTail(e.exitCodePath, 20).trim());
      await _finalize(e, project, m);
    } else if (e.heldReason?.startsWith('The execution workspace changed;') ==
            true &&
        survivors.isEmpty) {
      _finish(e, ExecutionState.cancelled, null);
    }
  }

  final Map<String, Completer<void>> _holds = {};

  /// How often a held execution re-checks what holds it without being woken (see the launch loop).
  Duration holdRecheck = const Duration(seconds: 20);

  /// Queued executions of [projectId] held back by the launch gate.
  List<Execution> heldFor(String projectId) => [
    for (final e in _executions.values)
      if (e.projectId == projectId &&
          e.state == ExecutionState.queued &&
          e.heldReason != null)
        e,
  ];

  /// Wakes held executions of [projectId] so each re-checks the launch
  /// gate; one that is still blocked simply holds again. Idempotent.
  int releaseHeld(String projectId) {
    var n = 0;
    for (final e in heldFor(projectId)) {
      final c = _holds[e.id];
      if (c != null && !c.isCompleted) {
        c.complete();
        n++;
      }
    }
    return n;
  }

  Future<Set<int>> _terminate(Execution e) async {
    if (!await isWrapperAlive(e.pid!, executionDir: e.dir)) {
      if (File(e.exitCodePath).existsSync()) return {}; // Already ended.
      throw ToolError(
        'The recorded process no longer matches this execution. No unverified process was signalled; logs and cancellation intent are preserved.',
      );
    }
    return terminateTree(e.pid!, e.pgid ?? e.pid!);
  }

  /// Stops every active execution (used on bridge shutdown when requested).
  Future<void> stopAll() async {
    for (final e
        in _executions.values.where((e) => isActive(e.state)).toList()) {
      await stop(e.id);
    }
  }

  void dispose() {
    _disposed = true;
    for (final c in _holds.values) {
      if (!c.isCompleted) c.complete();
    }
    for (final m in _monitors.values) {
      m.timer?.cancel();
    }
  }

  Future<void> _collectEvidence(
    Execution e,
    ProjectConfig project,
    _Monitor m, {
    bool runVerify = false,
  }) async {
    final evidence = <String, Object?>{
      'computed_at': DateTime.now().toUtc().toIso8601String(),
    };
    final git = gitFor(project);
    try {
      if (e.beforeTree != null) {
        final after = await git.snapshotTree();
        final afterHead = await git.headCommit();
        final nameStatus = await git.diffTrees(e.beforeTree!, after!, [
          '--name-status',
          '-M',
        ]);
        final stat = await git.diffTrees(e.beforeTree!, after, ['--stat=120']);
        final patch = await git.diffTrees(e.beforeTree!, after, [
          '--no-color',
          '-M',
        ]);
        File(e.diffPath).writeAsStringSync(patch);
        evidence['git'] = {
          'available': true,
          'before_tree': e.beforeTree,
          'after_tree': after,
          'head_before': e.beforeHead,
          'head_after': afterHead,
          if (afterHead != e.beforeHead && e.beforeHead != null)
            'new_commits': (await git.run([
              'log',
              '--format=%h %s',
              '${e.beforeHead}..$afterHead',
            ])).stdout.trim().split('\n'),
          'changed_files': [
            for (final l in nameStatus.split('\n'))
              if (l.trim().isNotEmpty) l.replaceAll('\t', ' '),
          ],
          'diffstat': stat.trim(),
          'diff_chars': patch.length,
          'diff_file': e.diffPath,
          'note':
              'Diff compares full working-tree snapshots taken by the '
              'bridge before and after the task, so pre-existing uncommitted '
              'changes are excluded.',
        };
      } else {
        evidence['git'] = {
          'available': false,
          'note': 'Project is not a git repository or the run never started.',
        };
      }
    } catch (err) {
      evidence['git'] = {'available': false, 'error': redact('$err')};
    }

    final status = StatusSnapshot.read(project);
    evidence['status_file'] = {
      'path': project.statusFile,
      'exists': status.exists,
      'changed': status.sha256 != e.statusShaBefore,
      'sha256_before': e.statusShaBefore,
      'sha256_after': status.sha256,
    };

    if (runVerify && project.verifyCommands.isNotEmpty) {
      final results = <Map<String, Object?>>[];
      for (final argv in project.verifyCommands) {
        results.add(await _runVerify(project, argv, e.id));
      }
      evidence['bridge_verify_commands'] = results;
    }

    final s = m.summary;
    final r = s.result;
    final reportedModel = s.model ?? e.reportedModel ?? AgentIds.unverifiedModel;
    evidence[BridgeKeys.agent] = e.agent;
    evidence[BridgeKeys.requestedModel] = e.requestedModel;
    evidence[BridgeKeys.reportedModel] = reportedModel;
    evidence[BridgeKeys.effort] = e.effort;
    evidence['claude'] = {
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: reportedModel,
      'session_id': s.sessionId ?? e.sessionId,
      'model': s.model ?? reportedModel,
      'permission_mode': s.permissionMode,
      'exit_code': e.exitCode,
      'result_subtype': r?['subtype'],
      'is_error': r?['is_error'],
      'terminal_reason': r?['terminal_reason'],
      'num_turns': r?['num_turns'],
      'duration_ms': r?['duration_ms'],
      'total_cost_usd': r?['total_cost_usd'],
      'permission_denials': [
        for (final d in s.permissionDenials) _describeDenial(d),
      ],
      'tool_calls': s.toolCalls,
      'tool_counts': s.toolCounts,
      'files_edited': s.filesEdited
          .map(
            (p) => p.startsWith('${project.path}/')
                ? p.substring(project.path.length + 1)
                : p,
          )
          .toList(),
      'commands_run': s.commands.length,
      'test_commands': [for (final c in s.testCommands) c.toJson()],
      'malformed_stream_lines': s.malformedLines,
      'final_response': s.finalResponse == null
          ? null
          : redact(s.finalResponse!),
    };
    final stderr = _readTail(e.stderrPath, 3000);
    if (stderr.trim().isNotEmpty) evidence['stderr_tail'] = redact(stderr);
    File(
      e.evidencePath,
    ).writeAsStringSync(const JsonEncoder.withIndent('  ').convert(evidence));
  }

  Future<Map<String, Object?>> _runVerify(
    ProjectConfig project,
    List<String> argv,
    String execId,
  ) async {
    final sw = Stopwatch()..start();
    try {
      final p = await Process.start(
        argv.first,
        argv.sublist(1),
        workingDirectory: project.path,
        environment: childEnvironment(execId, remove: project.claude.removeEnv),
        includeParentEnvironment: false,
      );
      final out = StringBuffer();
      final done = Future.wait([
        p.stdout.transform(utf8.decoder).forEach(out.write),
        p.stderr.transform(utf8.decoder).forEach(out.write),
      ]);
      final code = await p.exitCode.timeout(
        const Duration(minutes: 20),
        onTimeout: () {
          p.kill(ProcessSignal.sigkill);
          return -1;
        },
      );
      await done.timeout(const Duration(seconds: 5), onTimeout: () => []);
      final text = redact(out.toString());
      return {
        'command': argv.join(' '),
        'exit_code': code,
        'passed': code == 0,
        'duration_seconds': sw.elapsed.inSeconds,
        'output_tail': text.length > 3000
            ? '…[${text.length - 3000} earlier chars omitted]\n'
                  '${text.substring(text.length - 3000)}'
            : text,
      };
    } catch (err) {
      return {
        'command': argv.join(' '),
        'passed': false,
        'error': 'Could not run: $err',
      };
    }
  }

  Map<String, Object?>? readEvidence(Execution e) {
    final f = File(e.evidencePath);
    if (!f.existsSync()) return null;
    return jsonDecode(f.readAsStringSync()) as Map<String, Object?>;
  }

  String? readDiff(Execution e) {
    final f = File(e.diffPath);
    return f.existsSync() ? f.readAsStringSync() : null;
  }

  String _newId(DateTime now) {
    String two(int v) => v.toString().padLeft(2, '0');
    final rnd = Random.secure();
    final suffix = List.generate(
      3,
      (_) => rnd.nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    return 'exec_${now.year}${two(now.month)}${two(now.day)}_'
        '${two(now.hour)}${two(now.minute)}${two(now.second)}_$suffix';
  }
}

/// Environment for Claude Code and verify commands: the user's environment
/// (so Claude Code's own login keeps working) minus the bridge's settings
/// and markers that would make Claude Code think it is nested in a session.
Map<String, String> childEnvironment(
  String executionId, {
  List<String> remove = const [],
  Map<String, String> extra = const {},
}) {
  final env = Map<String, String>.from(Platform.environment)
    ..removeWhere(
      (k, _) =>
          remove.contains(k) ||
          k.startsWith('BRIDGE_') ||
          k.startsWith('AI_BRIDGE') ||
          k == 'CLAUDECODE' ||
          k == 'CLAUDE_CODE_ENTRYPOINT' ||
          // Subscription-only billing: no API keys or provider overrides,
          // whatever the bridge's own environment contains.
          isBlockedEnvVar(k),
    );
  env['CLAUDE_BRIDGE_EXECUTION_ID'] = executionId;
  env.addAll(extra);
  return env;
}

/// Resolves a bare executable name against PATH (plus ~/.local/bin, where
/// the Claude Code installer puts `claude`).
String resolveExecutable(String name) {
  if (name.contains('/')) return name;
  final home = Platform.environment['HOME'] ?? '';
  final dirs = [
    ...(Platform.environment['PATH'] ?? '').split(':'),
    '$home/.local/bin',
    '/opt/homebrew/bin',
    '/usr/local/bin',
  ];
  for (final d in dirs) {
    if (d.isEmpty) continue;
    final f = File('$d/$name');
    if (f.existsSync()) return f.path;
  }
  throw ToolError(
    'Cannot find "$name" on PATH. Set claude.executable in the '
    'bridge config to its absolute path.',
  );
}

Object? _describeDenial(Object? d) {
  if (d is! Map) return d;
  final input = d['tool_input'];
  String? detail;
  if (input is Map) {
    detail = (input['command'] ?? input['file_path'] ?? input['url'])
        ?.toString();
  }
  return {
    'tool': d['tool_name'],
    if (detail != null) 'target': _clip(redact(detail), 300),
  };
}

String _readTail(String path, int max) {
  final f = File(path);
  if (!f.existsSync()) return '';
  final len = f.lengthSync();
  final raf = f.openSync();
  try {
    final start = len > max ? len - max : 0;
    raf.setPositionSync(start);
    return utf8.decode(raf.readSync(len - start), allowMalformed: true);
  } finally {
    raf.closeSync();
  }
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

/// The sentence added to every assignment: scratch files go in the run's own
/// folder, which the Bridge deletes when the run is final.
String runScratchNote(String scratchDir, {String? cleanTool}) =>
    'Scratch files: use $scratchDir (the TMPDIR of this run) for every temporary or scratch file; the Bridge deletes it when the run ends. Leave no temporary files anywhere else.'
    '${cleanTool == null ? '' : ' To delete scratch files or folders during the run, use `$cleanTool scratch-clean <paths>` (it deletes only inside $scratchDir; rm -rf is denied).'}';

/// [args] with the scratch-clean helper allowed in the `--settings` permissions (Claude Code), so a run can tidy its own
/// scratch folder without a prompt. The deny list is untouched: `rm -rf` stays denied everywhere. Unchanged when there is
/// no helper or no `--settings` JSON.
List<String> withScratchClean(List<String> args, String? cleanTool) {
  final i = args.indexOf('--settings');
  if (cleanTool == null || i < 0 || i + 1 >= args.length) return args;
  try {
    final settings = (jsonDecode(args[i + 1]) as Map).cast<String, Object?>();
    final permissions = ((settings['permissions'] as Map?) ?? const {}).cast<String, Object?>();
    final allow = [...((permissions['allow'] as List?) ?? const []), 'Bash($cleanTool scratch-clean *)'];
    return [...args]..[i + 1] = jsonEncode({
      ...settings,
      'permissions': {...permissions, 'allow': allow},
    });
  } catch (_) {
    return args;
  }
}

/// [args] with the project's branch rule (branch_rule.dart) in the system prompt; unchanged without a branch policy.
List<String> withBranchRule(List<String> args, ProjectConfig project) {
  final note = branchRuleNote(project);
  return note == null ? args : withScratchNote(args, note);
}

/// [args] with [note] added to the `--append-system-prompt` value (or as one
/// when absent); unchanged for an agent CLI without that option.
List<String> withScratchNote(List<String> args, String note) {
  final i = args.indexOf('--append-system-prompt');
  if (i >= 0 && i + 1 < args.length) {
    return [...args]..[i + 1] = '${args[i + 1]}\n\n$note';
  }
  return args;
}

/// Deletes [e]'s scratch folder when it is final. Only the exact folder
/// `<execution dir>/tmp` is ever removed, and only after its resolved path
/// is verified to be inside that execution's own folder (a symlink or any
/// other path is refused and nothing is deleted). Returns whether a folder
/// was deleted.
bool removeRunScratch(Execution e) {
  try {
    final scratch = Directory(e.scratchDir);
    if (!scratch.existsSync()) return false;
    // A symlink (even to a folder) is never followed or deleted through.
    if (FileSystemEntity.isLinkSync(e.scratchDir)) return false;
    final runDir = Directory(e.dir).resolveSymbolicLinksSync();
    final resolved = scratch.resolveSymbolicLinksSync();
    if (resolved != '$runDir/tmp') return false;
    scratch.deleteSync(recursive: true);
    return true;
  } on FileSystemException catch (err) {
    log('Could not remove the scratch folder of ${e.id}: $err');
    return false;
  }
}
