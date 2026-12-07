import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../review/bridge_constants.dart';

/// `finalizing`: Claude Code's process has exited and the bridge is
/// collecting evidence (git snapshot, verify commands). Only after that does
/// an execution become completed or failed.
enum ExecutionState {
  queued,
  running,
  finalizing,
  completed,
  failed,
  cancelled,
}

bool isActive(ExecutionState s) =>
    s == ExecutionState.queued ||
    s == ExecutionState.running ||
    s == ExecutionState.finalizing;

/// Persistent record of one Claude Code run, stored as meta.json in the
/// execution's directory alongside its prompt, raw stream and logs.
class Execution {
  Execution({
    required this.id,
    required this.projectId,
    required this.dir,
    required this.createdAt,
    required this.promptSha256,
    required this.promptChars,
    required this.sessionMode,
    this.state = ExecutionState.queued,
  });

  final String id;
  final String projectId;
  final String dir;
  final DateTime createdAt;
  final String promptSha256;
  final int promptChars;

  /// 'continue' (resume the project's last agent session) or 'new'.
  final String sessionMode;

  /// Execution agent identifier (`claude`, `agy`, ...). Historical records
  /// without this field default to `claude`.
  String agent = AgentIds.claude;

  /// Model requested for this execution (from assignment override or project
  /// default), or null when the CLI's own default was used.
  String? requestedModel;

  /// Model independently reported by the CLI stream, or `'unverified'` when
  /// the CLI does not emit a model identifier in its output stream.
  String? reportedModel;

  /// Reasoning effort requested for this execution, when configured.
  String? effort;

  ExecutionState state;
  DateTime? startedAt;
  DateTime? finishedAt;

  /// When the bridge saw Claude Code's process end (before finalization).
  DateTime? processEndedAt;

  /// Subscription-only verification before launch, plus the auth source
  /// Claude Code reported at start (`init_api_key_source`).
  Map<String, Object?>? auth;

  /// The finished execution this one continues (the next engineering
  /// cycle after a review). At most one execution may follow another.
  String? followsExecutionId;

  /// What the assignment is for and how it will be judged, as ChatGPT
  /// stated them when launching (shown with the full prompt).
  String? objective;
  String? acceptanceCriteria;

  /// "2 of 3" inside an approved batch.
  String? batchCycle;

  /// Under which authorization it was started: "manual", "batch",
  /// "autonomous" (persistent routine-development authorization, after an
  /// accepted predecessor) or "autonomous_correction" (the same
  /// authorization, correcting a predecessor reviewed needs_correction).
  String launchAuthority = 'manual';

  /// Provenance of a continuation, fixed at launch: kind (next or
  /// correction), the predecessor and its review as recorded then, its
  /// unresolved problems, excluded denied operations, the correction
  /// reason and the tests to rerun.
  Map<String, Object?>? continuation;
  String? resumedSessionId;
  String? sessionId;
  int? pid;
  int? pgid;
  int? exitCode;
  String? error;
  bool cancelRequested = false;

  /// Who cancelled this execution, when and why (the owner's explicit Stop
  /// Execution). Null for runs that were never cancelled by a person.
  Map<String, Object?>? cancellation;

  /// Why a queued execution has not been spawned yet: automation is paused
  /// or stopped. The assignment waits (still queued, never cancelled) until
  /// automation allows it or the owner cancels it.
  String? heldReason;

  /// The engineering milestone this execution belongs to, as supplied with
  /// the assignment. Distinct from the Bridge's execution count, the batch
  /// cycle and the correction attempt.
  int? milestoneNumber;
  String? milestoneName;

  /// 1 for the first correction of a milestone, 2 for the next, ...
  int? correctionAttempt;
  bool timedOut = false;
  bool interrupted = false;
  bool resumeFallback = false;
  String? beforeTree;
  String? beforeHead;
  String? statusShaBefore;
  int deadlineMinutes = 0;

  /// Where the Bridge launched Claude Code: hostname, architecture, OS and
  /// workspace, recorded at launch (null for runs started before).
  Map<String, Object?>? host;

  /// The checkout's branch and HEAD when the process was spawned (projects with a branch policy; see branch_rule.dart).
  Map<String, Object?>? launchGit;

  /// What the Bridge found and did about the branch when the run ended: `on_allowed_branch`,
  /// `returned_to_allowed_branch` or `finished_on_wrong_branch` (with the branch, commit and the owner's action).
  Map<String, Object?>? branchCheck;

  /// Stable predecessor eligibility identity. Excludes polling/report telemetry.
  static String reviewEvidenceIdentity(Map<String, Object?> record) => sha256.convert(utf8.encode(jsonEncode({
    for (final key in ['review','review_disposition','verification','change_scope','errors','unresolved_new','new_regressions','denials_needing_user','denied_commands','unresolved_items','recovery','classifier']) key:record[key],
  }))).toString();

  String get promptPath => '$dir/prompt.txt';

  /// The run's scratch folder (TMPDIR of the agent process).
  String get scratchDir => '$dir/tmp';
  String get stdoutPath => '$dir/claude_stream.jsonl';
  String get stderrPath => '$dir/claude_stderr.log';
  String get exitCodePath => '$dir/exit_code';
  String get evidencePath => '$dir/evidence.json';
  String get diffPath => '$dir/changes.diff';
  String get metaPath => '$dir/meta.json';

  /// Lifecycle for display: the persisted state, with failed executions
  /// whose process vanished reported as `interrupted`.
  String get lifecycle => state == ExecutionState.failed && interrupted
      ? 'interrupted'
      : state.name;

  Duration? get duration {
    final start = startedAt;
    if (start == null) return null;
    return (finishedAt ?? DateTime.now().toUtc()).difference(start);
  }

  Map<String, Object?> toJson() => {
    'id': id,
    'project_id': projectId,
    BridgeKeys.agent: agent,
    BridgeKeys.requestedModel: requestedModel,
    BridgeKeys.reportedModel: reportedModel,
    BridgeKeys.effort: effort,
    'state': state.name,
    'created_at': createdAt.toIso8601String(),
    'started_at': startedAt?.toIso8601String(),
    'finished_at': finishedAt?.toIso8601String(),
    'process_ended_at': processEndedAt?.toIso8601String(),
    'auth': auth,
    'follows_execution_id': followsExecutionId,
    'objective': objective,
    'acceptance_criteria': acceptanceCriteria,
    'batch_cycle': batchCycle,
    'launch_authority': launchAuthority,
    'continuation': ?continuation,
    'prompt_sha256': promptSha256,
    'prompt_chars': promptChars,
    'session_mode': sessionMode,
    'resumed_session_id': resumedSessionId,
    'session_id': sessionId,
    'pid': pid,
    'pgid': pgid,
    'exit_code': exitCode,
    'error': error,
    'cancel_requested': cancelRequested,
    'cancellation': ?cancellation,
    'held_reason': heldReason,
    'milestone_number': milestoneNumber,
    'milestone_name': milestoneName,
    'correction_attempt': correctionAttempt,
    'timed_out': timedOut,
    'interrupted': interrupted,
    'resume_fallback': resumeFallback,
    'before_tree': beforeTree,
    'before_head': beforeHead,
    'status_sha_before': statusShaBefore,
    'deadline_minutes': deadlineMinutes,
    'host': ?host,
    'launch_git': ?launchGit,
    'branch_check': ?branchCheck,
  };

  static Execution fromJson(Map<String, dynamic> j, String dir) {
    DateTime? t(String k) =>
        j[k] == null ? null : DateTime.parse(j[k] as String);
    return Execution(
        id: j['id'] as String,
        projectId: j['project_id'] as String,
        dir: dir,
        createdAt: t('created_at')!,
        promptSha256: j['prompt_sha256'] as String,
        promptChars: j['prompt_chars'] as int,
        sessionMode: j['session_mode'] as String,
        state: ExecutionState.values.byName(j['state'] as String),
      )
      ..startedAt = t('started_at')
      ..finishedAt = t('finished_at')
      ..processEndedAt = t('process_ended_at')
      ..agent = (j[BridgeKeys.agent] as String?) ?? AgentIds.claude
      ..requestedModel =
          (j[BridgeKeys.requestedModel] as String?) ??
          (j[BridgeKeys.model] as String?)
      ..reportedModel =
          (j[BridgeKeys.reportedModel] as String?) ??
          (j[BridgeKeys.model] as String?)
      ..effort = j[BridgeKeys.effort] as String?
      ..auth = (j['auth'] as Map?)?.cast<String, Object?>()
      ..followsExecutionId = j['follows_execution_id'] as String?
      ..objective = j['objective'] as String?
      ..acceptanceCriteria = j['acceptance_criteria'] as String?
      ..batchCycle = j['batch_cycle'] as String?
      ..launchAuthority = j['launch_authority'] as String? ?? 'manual'
      ..continuation = (j['continuation'] as Map?)?.cast<String, Object?>()
      ..resumedSessionId = j['resumed_session_id'] as String?
      ..sessionId = j['session_id'] as String?
      ..pid = j['pid'] as int?
      ..pgid = j['pgid'] as int?
      ..exitCode = j['exit_code'] as int?
      ..error = j['error'] as String?
      ..cancelRequested = j['cancel_requested'] as bool? ?? false
      ..cancellation = (j['cancellation'] as Map?)?.cast<String, Object?>()
      ..heldReason = j['held_reason'] as String?
      ..milestoneNumber = j['milestone_number'] as int?
      ..milestoneName = j['milestone_name'] as String?
      ..correctionAttempt = j['correction_attempt'] as int?
      ..timedOut = j['timed_out'] as bool? ?? false
      ..interrupted = j['interrupted'] as bool? ?? false
      ..resumeFallback = j['resume_fallback'] as bool? ?? false
      ..beforeTree = j['before_tree'] as String?
      ..beforeHead = j['before_head'] as String?
      ..statusShaBefore = j['status_sha_before'] as String?
      ..deadlineMinutes = j['deadline_minutes'] as int? ?? 0
      ..host = (j['host'] as Map?)?.cast<String, Object?>()
      ..launchGit = (j['launch_git'] as Map?)?.cast<String, Object?>()
      ..branchCheck = (j['branch_check'] as Map?)?.cast<String, Object?>();
  }

  /// This machine as the Bridge sees it, for [host].
  static Map<String, Object?> currentHost(String workspace) => {
    'hostname': Platform.localHostname,
    'arch': Platform.version.split(' on ').last.replaceAll('"', ''),
    'os': Platform.operatingSystemVersion,
    'workspace': workspace,
  };

  void save() {
    final tmp = File('$metaPath.tmp');
    tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(toJson()));
    tmp.renameSync(metaPath);
  }
}
