import '../state_file.dart';
import 'decisions.dart' show unresolvedDecisionStates;
import 'event_timeline.dart' show pacificDisplay;
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import '../chatgpt/chrome_chat.dart';
import 'review_claims.dart';

/// Handoff records that are finished (never touched again).
/// Handoff records that are finished. `uncertain` waits for the user's
/// reconciliation; `failed`, `unanswered`, `acknowledged_no_review` and
/// `reviewed_no_continuation` exist only in records from before delivery
/// retries and response tracking became unlimited. `held` is finished
/// unless it is `resumable` (a pause or stop the user may lift).
const _finalStates = {
  'continued',
  'superseded',
  'reviewed_no_continuation',
  'acknowledged_no_review',
  'unanswered',
  'uncertain',
  'failed',
  'held',
};

class HandoffSettings {
  HandoffSettings({
    required this.conversationUrl,
    this.cloudCheckInterval = const Duration(minutes: 60),
    this.wakeDisplays = false,
    this.projects,
  });

  final String conversationUrl;

  /// `projects`: the projects whose completions go to this conversation
  /// (the conversation belongs to them). Null: every project. Others are
  /// reviewed and reported only by their cloud path (MCP Events), so a
  /// self-test never lands in the owner's project conversation.
  final Set<String>? projects;

  /// Whether completions of [projectId] are handed off here.
  bool serves(String projectId) => projects?.contains(projectId) ?? true;

  /// How often the user's scheduled task checks (`cloud_check_minutes`,
  /// default hourly, as the task was specified). Only used to space the
  /// agent's two observations before it takes over a scheduled-task review
  /// that made no progress; it never expires anything.
  /// (`response_timeout_minutes` is no longer used: a delivered handoff
  /// stays tracked until it is reviewed or continued.)
  final Duration cloudCheckInterval;

  /// `wake_displays_for_handoff` (default false): see [ChromeChat.wakeDisplays].
  final bool wakeDisplays;

  static final _conversation = RegExp(
    r'^https://chatgpt\.com/c/[0-9a-f-]{20,}$',
  );

  /// Whether [url] is an exact regular ChatGPT conversation link.
  static bool validUrl(String url) => _conversation.hasMatch(url);

  HandoffSettings withUrl(String url) => HandoffSettings(
    conversationUrl: url,
    cloudCheckInterval: cloudCheckInterval,
    wakeDisplays: wakeDisplays,
    projects: projects,
  );

  /// From `chatgpt_handoff` in the bridge config; null when not set up.
  static HandoffSettings? fromJson(Map<String, dynamic>? j) {
    if (j == null) return null;
    final url = j['conversation_url'] as String?;
    if (url == null || !_conversation.hasMatch(url)) {
      throw ArgumentError(
        'chatgpt_handoff.conversation_url must be an exact regular ChatGPT '
        'conversation link (https://chatgpt.com/c/<id>).',
      );
    }
    return HandoffSettings(
      conversationUrl: url,
      cloudCheckInterval: Duration(
        minutes: (j['cloud_check_minutes'] as num?)?.toInt() ?? 60,
      ),
      wakeDisplays: j['wake_displays_for_handoff'] == true,
      projects: (j['projects'] as List?)?.map((p) => '$p').toSet(),
    );
  }
}

/// Sets `chatgpt_handoff.conversation_url` in the bridge config file and
/// returns the previous URL. Nothing is written when [url] is invalid
/// (ArgumentError) or unchanged. Other settings are kept; the write is
/// atomic, so a running agent never reads a half-written file.
String? updateConversationUrl(String configPath, String url) {
  if (!HandoffSettings.validUrl(url)) {
    throw ArgumentError(
      'Not a ChatGPT conversation link: "$url". Use the exact '
      'https://chatgpt.com/c/<id> address of the conversation.',
    );
  }
  return updateHandoffSetting(configPath, 'conversation_url', url) as String?;
}

/// Sets `chatgpt_handoff.<key>` in the bridge config file and returns the
/// previous value; nothing is written when it is unchanged. Other settings
/// and the file mode are kept; the write is atomic.
Object? updateHandoffSetting(String configPath, String key, Object? value) {
  final f = File(configPath);
  final raw = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
  final hand = (raw['chatgpt_handoff'] as Map?)?.cast<String, dynamic>() ?? {};
  final old = hand[key];
  if (old == value) return old;
  raw['chatgpt_handoff'] = {...hand, key: value};
  final tmp = File('$configPath.tmp')
    ..writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(raw)}\n');
  Process.runSync('chmod', [
    (f.statSync().mode & 0x1ff).toRadixString(8),
    tmp.path,
  ]);
  tmp.renameSync(configPath);
  return old;
}

/// A strictly read-only connectivity diagnostic for a regular ChatGPT
/// scheduled task: one get_automation_status call (no review claim, no
/// write), then a report. Run it before any review-capable task.
String scheduledTaskDiagnostic(String projectId) =>
    '''
AI Bridge connectivity diagnostic (read-only). Use only the AI Bridge plugin.

1. Call get_automation_status with project "$projectId". Call no other AI Bridge tool: not get_pending_handoff, set_review_status, run_claude_task, propose_next_assignment, pause_automation, stop_automation or resume_automation.
2. Post one short report: whether the call reached the plugin and succeeded; the automation state; the active execution id and state, or none; whether autonomous development is enabled and why the next cycle is blocked, if it is; the time of this run; and which model you are running as, if you know it (otherwise say unknown).
3. If the plugin is not available in this task, or the call fails or asks for an approval, report exactly what happened and stop. Do not retry and do not work around it.''';

/// The instruction for a regular ChatGPT scheduled task (about hourly) in
/// the orchestrating conversation: the cloud fallback for reviews while the
/// Mac cannot take a Chrome handoff. Pasted by the user; the bridge never
/// creates or activates the task.
String scheduledTaskInstruction(String projectId) =>
    '''
AI Bridge: hourly review check for $projectId. Use only the AI Bridge plugin.

1. Call get_pending_handoff with project "$projectId" and source "scheduled_task". Follow its action exactly.
2. If the action is wait, none, paused or stopped, or nothing is pending: do nothing else and post nothing. End the run.
3. If the action is review (this run now holds that review; it never expires): call get_completion_event or get_review_evidence for the named execution, then get_error_report, get_test_evidence and get_code_changes as needed. Judge the bridge-verified evidence (code changes, the tests actually run, errors and permission denials), not Claude Code's own claims, against the assignment's objective and acceptance criteria. Record the decision with set_review_status, passing the review_token that get_pending_handoff returned: reviewed with acceptance_met, needs_correction with open_issues for correctable engineering failures, or user_decision_required=true for anything that needs me. A timeout, failing tests, analyzer findings, application errors or a failed run whose recovery assessment (in the completion record) is recoverable are correctable: record needs_correction, not user_decision_required, and keep the partial work. Then call get_pending_handoff again with source "scheduled_task".
4. Launch a successor only when get_pending_handoff then says start_next_cycle or start_correction_cycle, and at most one per run. First post the complete, untruncated next assignment with its objective and measurable acceptance criteria, record it with propose_next_assignment, then call run_claude_task with follows_execution_id set to the reviewed execution, objective, acceptance_criteria and shown_to_user=true (for a correction also continuation_kind "correction" and correction_reason).
5. Do not launch; record user_decision_required and tell me instead, when the work needs a protected operation (publishing, production migrations, approving source facts, credentials, irreversible Git, deleting protected material), missing source evidence, a domain rules or source interpretation, or an architecture decision. Never approve authoritative source facts or interpretations, never deploy or publish, and never retry or work around an operation the bridge denied.
6. If a bridge tool is unavailable or fails, or an action is waiting for my approval, say so in one line and end the run; the next run continues it. Do not retry in a loop. If set_review_status says the review_token is no longer valid, record nothing and end the run.
7. When you reviewed or launched something, post a short update: the execution reviewed, the verified results, remaining errors, your decision, and the full next assignment if one was launched.''';

/// The completion report ChatGPT is asked to post for the user, so they
/// never have to ask whether Claude Code finished.
const _report =
    'Post a completion report for me: execution id and status; substantive '
    'changes; search and review-quality improvements; tests actually run '
    'and results; errors, regressions and permission denials; whether the '
    'acceptance criteria were met; the recommended next assignment or '
    'correction; whether the next cycle needs my approval.';

/// The leading time line of a message the Bridge posts in the ChatGPT conversation (2026-11-25: the owner could not tell the
/// messages apart). It names the moment the message is about (the run's finish, in Pacific time), the project and what
/// happened, and is derived only from recorded facts, so the same message is always the same text (the Bridge recognizes its
/// own messages by exact match). Empty when the time is unknown.
String messageTimeLine(DateTime? at, String projectId, String what) =>
    at == null ? '' : '[${pacificDisplay(at)} · $projectId · $what] ';

/// Asks ChatGPT to date its own reply the same way, so its replies in the chat are told apart too.
const _replyTimeLine = ' Begin your reply with the bracketed time line at the start of this message.';

/// The message posted to the conversation when a completion needs its
/// independent review. Single line (no newlines); identifiers and
/// instructions only, the evidence is fetched through MCP. A successful
/// exit is never acceptance. [finishedAt] (the run's recorded finish) puts the time line first; null keeps the older,
/// undated form.
String handoffMessage({
  required String eventId,
  required String projectId,
  required String executionId,
  required String outcome,
  required Object? exitCode,
  required bool test,
  bool autonomous = false,
  int? reviewToken,
  DateTime? finishedAt,
}) {
  final token = reviewToken == null ? '' : ' with review_token=$reviewToken';
  final stamp = messageTimeLine(finishedAt, projectId, 'run $executionId finished, review requested');
  final next = test
      ? 'Do not continue: this is a test.'
      : autonomous
      ? 'If I asked for approval first, or it needs my decision (protected '
            'operation, architecture, domain interpretation, missing source '
            'evidence), record user_decision_required and wait for me. '
            'Otherwise only when get_pending_handoff says start_next_cycle or '
            'start_correction_cycle: show me the full next assignment with '
            'objective and acceptance criteria, record it with '
            'propose_next_assignment, then run_claude_task with '
            'follows_execution_id="$executionId" and shown_to_user=true '
            '(a correction: continuation_kind="correction", '
            'correction_reason).'
      : 'Continue only if an approved batch allows it and I did not ask to '
            'approve first: show me the full next assignment, then '
            'run_claude_task with follows_execution_id="$executionId". '
            'Otherwise propose the next step and wait for my approval.';
  return '$stamp${test ? 'TEST handoff (review only; do not start any task). ' : ''}'
      'AI Bridge handoff $eventId: $projectId execution '
      '$executionId finished $outcome (exit ${exitCode ?? '-'}). Review it '
      'independently with the AI Bridge plugin; exit 0 is not '
      'acceptance. 1) get_pending_handoff (project "$projectId", source '
      '"conversation"); if another reviewer holds it, tell me and stop. '
      '2) get_completion_event (event_id "$eventId"), get_review_evidence, '
      'get_test_evidence, get_error_report, get_code_changes; Claude '
      'Code\'s own report is only a claim. 3) set_review_status$token: '
      'reviewed with acceptance_met, needs_correction with open_issues, or '
      'user_decision_required. 4) $_report 5) $next Never deploy, publish, '
      'approve source facts or do destructive cleanup.${stamp.isEmpty ? '' : _replyTimeLine}';
}

/// The one notification for a completion whose review another path (the
/// scheduled task, or the MCP Events automation in its own ChatGPT chat)
/// already recorded while this conversation could not be reached: a report
/// of that review, never a second review request. When the review requires
/// the owner's decision it carries the approval request: the decision id,
/// what is proposed (as the review stated it) and how it is resolved.
String reportMessage({
  required String eventId,
  required String projectId,
  required String executionId,
  required String outcome,
  required Object? exitCode,
  required bool test,
  String reviewedBy = 'the scheduled task',
  String? review,
  Map<String, Object?>? decision,
  String? successor,
  DateTime? finishedAt,
}) {
  final d = decision;
  final stamp = messageTimeLine(finishedAt, projectId, 'run $executionId finished, already reviewed');
  final approval = d == null
      ? ''
      : ' OWNER APPROVAL REQUIRED: decision ${d['id']} (${d['kind']}) is '
            '${d['state']}. Proposed and why it needs me: '
            '${_oneLine('${d['operation']}', 700)} Show me this request and '
            'the options; do not approve or reject it yourself. Only when I '
            'decide in my own words, record it with resolve_user_decision '
            '(project "$projectId", decision_id "${d['id']}", quoting me). '
            'Nothing that depends on it may start before then.';
  return '${stamp}AI Bridge handoff $eventId: $projectId execution '
      '$executionId finished $outcome (exit ${exitCode ?? '-'}) and was '
      'already reviewed by $reviewedBy'
      '${review == null ? '' : ' (${_oneLine(review, 120)})'}. Do not review '
      'it again or change that decision. Read it with get_completion_event '
      '(event_id "$eventId") and get_pending_handoff (project "$projectId", '
      'source "conversation").$approval'
      '${successor == null ? '' : ' It was already continued as $successor: start no other successor.'}'
      ' $_report Start nothing new unless get_pending_handoff allows it and I '
      'did not ask to approve first. Never deploy, publish, approve source '
      'facts or do destructive cleanup.${stamp.isEmpty ? '' : _replyTimeLine}';
}

String _oneLine(String s, int n) {
  final t = s.replaceAll(RegExp(r'\s+'), ' ').trim();
  return t.length <= n ? t : '${t.substring(0, n)}…';
}

/// Event-driven delivery of completion handoffs to the user's ChatGPT
/// conversation, and tracking of what ChatGPT did next, from the bridge's
/// own records only (review status, acknowledgements, successor
/// executions). It never reads ChatGPT's replies and never starts Claude
/// Code: continuation happens only when ChatGPT itself calls
/// run_claude_task through the bridge, under its usual controls.
///
/// Runs as its own process (the handoff agent) next to the bridge and
/// reads the bridge's state directory; the bridge itself is unchanged.
class ChatgptHandoffAgent {
  ChatgptHandoffAgent(
    this.stateDir, {
    required this.settings,
    required this.channel,
    this.retryDelays = const [
      Duration(minutes: 1),
      Duration(minutes: 3),
      Duration(minutes: 10),
      Duration(minutes: 30),
      Duration(minutes: 60),
    ],
    this.log = print,
    this.sessionRecheck = const Duration(minutes: 1),
    this.notify,
    ReviewClaims? claims,
  }) : claims = claims ?? ReviewClaims(stateDir);

  /// Tells the owner on this Mac when only they can unblock a handoff (a
  /// draft in the ChatGPT composer, which is never overwritten). Optional.
  final Future<void> Function(String title, String message)? notify;

  /// Shared with the bridge's get_pending_handoff: a completion that a
  /// scheduled task (or the conversation itself) is reviewing is not
  /// delivered meanwhile, and a delivered one is claimed for the local path.
  final ReviewClaims claims;

  /// Whether a handoff could go out through Chrome right now (heartbeat).
  Map<String, Object?>? _local;
  Timer? _observe;

  /// While the Mac's session cannot show Chrome (locked screen, displays
  /// asleep, screen saver, Chrome closed), a handoff waits, rechecked this
  /// often, for as long as it takes; waiting never counts as an attempt.
  final Duration sessionRecheck;

  final String stateDir;

  /// The conversation and timeouts; the URL can change while running
  /// ([useConversationUrl]).
  HandoffSettings settings;
  final ChatChannel channel;

  /// Backoff between delivery attempts that did not go through (busy
  /// composer, page not ready, network); the last delay repeats without a
  /// limit. Bounded resource use, never a give-up.
  final List<Duration> retryDelays;
  final void Function(String) log;

  final List<StreamSubscription<FileSystemEvent>> _watches = [];
  Timer? _debounce;
  Timer? _heartbeat;
  final Map<String, Timer> _timers = {};
  Future<void> _chain = Future.value();
  bool _stopped = false;

  String get _dir => '$stateDir/chatgpt_handoff';
  String get _controlPath => '$_dir/control.json';
  String _recordPath(String eventId) => '$_dir/handoffs/$eventId.json';
  String get _ownTextsPath => '$_dir/own_texts.json';

  /// SHA-256 of a message's exact text, as the helper computes it.
  static String textDigest(String text) =>
      sha256.convert(utf8.encode(text.trim())).toString();

  /// Every text the Bridge itself put into the conversation's composer, by
  /// digest: messages before they are entered, what a failed attempt left
  /// behind, and messages regenerated from the handoff records. Only an
  /// exact digest match makes the composer's text the Bridge's own; length,
  /// form or similarity never do.
  Map<String, Object?> get ownTexts => readJson(_ownTextsPath);

  /// Records [digest] once (the agent is the only writer: agent.lock).
  void _recordOwnText(String digest, Map<String, Object?> what) =>
      _recordOwnTexts({digest: what});

  void _recordOwnTexts(Map<String, Map<String, Object?>> texts) {
    final all = ownTexts;
    final at = DateTime.now().toUtc().toIso8601String();
    final fresh = {
      for (final MapEntry(:key, :value) in texts.entries)
        if (!all.containsKey(key)) key: {...value, 'at': at},
    };
    if (fresh.isNotEmpty) writeJson(_ownTextsPath, {...all, ...fresh});
  }

  // ------------------------------------------------------------- control

  /// `{}` when the file is missing; a fault marker (`state_fault`) when it is damaged or unreadable, never `{}`:
  /// an absent handoff record means "not handed off yet", and a damaged one must not be read that way.
  static Map<String, Object?> readJson(String path) {
    final r = readStateJson(path);
    if (r.missing) return {};
    return r.fault != null ? faultMarker(r.fault!) : r.map!;
  }

  /// Refuses to replace a damaged record (the pre-send save therefore fails and nothing is sent twice).
  static void writeJson(String path, Map<String, Object?> j) {
    guardWrite(path);
    writeAtomic(path, const JsonEncoder.withIndent(' ').convert(j));
  }

  Map<String, Object?> get control => readJson(_controlPath);

  /// Explicit, local enablement (CLI). Persistent: it stays on (across
  /// bridge, agent and Mac restarts) until the user disables it. Enabling
  /// again while on changes nothing; after a disable, only completions
  /// from the new enablement on are handed off.
  static Map<String, Object?> enable(
    String stateDir,
    HandoffSettings settings, {
    required String by,
  }) {
    final path = '$stateDir/chatgpt_handoff/control.json';
    final before = readJson(path);
    if (before['enabled'] == true) return before;
    final c = {
      'enabled': true,
      'enabled_at': DateTime.now().toUtc().toIso8601String(),
      'enabled_by': by,
      'delivered': before['delivered'] ?? 0,
    };
    writeJson(path, c);
    return c;
  }

  static Map<String, Object?> disable(
    String stateDir, {
    required String reason,
  }) {
    final path = '$stateDir/chatgpt_handoff/control.json';
    final c = {
      ...readJson(path),
      'enabled': false,
      'disabled_at': DateTime.now().toUtc().toIso8601String(),
      'disabled_reason': reason,
    };
    writeJson(path, c);
    return c;
  }

  // ------------------------------------------------------------- records

  Map<String, Object?>? record(String eventId) {
    final j = readJson(_recordPath(eventId));
    return j.isEmpty ? null : j;
  }

  List<Map<String, Object?>> records() {
    final d = Directory('$_dir/handoffs');
    if (!d.existsSync()) return [];
    return [
      for (final f in d.listSync().whereType<File>())
        if (f.path.endsWith('.json')) readJson(f.path),
    ]..sort((a, b) => '${a['created_at']}'.compareTo('${b['created_at']}'));
  }

  void _save(Map<String, Object?> r) {
    r['updated_at'] = DateTime.now().toUtc().toIso8601String();
    writeJson(_recordPath(r['event_id'] as String), r);
  }

  /// Creates the record for [eventId] exactly once (exclusive create).
  bool _create(Map<String, Object?> r) {
    final f = File(_recordPath(r['event_id'] as String))
      ..parent.createSync(recursive: true);
    try {
      f.createSync(exclusive: true);
    } on FileSystemException {
      return false;
    }
    // The exclusive create above left an empty placeholder this call owns; writing the first record over it is not
    // replacing damage, so the guard is bypassed here only.
    r['updated_at'] = DateTime.now().toUtc().toIso8601String();
    writeAtomic(
      _recordPath(r['event_id'] as String),
      const JsonEncoder.withIndent(' ').convert(r),
    );
    return true;
  }

  // ------------------------------------------------------------- running

  /// Starts watching the bridge's state: completion events (new work),
  /// execution and automation records (ChatGPT's follow-up). Event
  /// driven; timers only for retries, response timeouts and a heartbeat.
  Future<void> start() async {
    _seedOwnTexts();
    for (final r in records()) {
      if (r['state'] == 'delivering') {
        // Interrupted mid-delivery: the message may have been sent, so it
        // is never sent again.
        _save({
          ...r,
          'state': 'uncertain',
          'note': 'The agent stopped while delivering; not resent.',
        });
      }
    }
    for (final sub in [
      'completion_events',
      'executions',
      'automation',
      'batches',
      'chatgpt_handoff/requests',
    ]) {
      final d = Directory('$stateDir/$sub')..createSync(recursive: true);
      _watches.add(
        d.watch(recursive: sub == 'executions').listen((ev) {
          final name = ev.path.split('/').last;
          if (sub == 'executions' &&
              name != 'completion.json' &&
              name != 'meta.json') {
            return;
          }
          if (name.endsWith('.tmp') || name.endsWith('.lock')) return;
          _debounce?.cancel();
          _debounce = Timer(const Duration(milliseconds: 400), scan);
        }),
      );
    }
    await _observeLocal();
    _heartbeat = Timer.periodic(const Duration(minutes: 1), (_) => _beat());
    _observe = Timer.periodic(sessionRecheck, (_) => _observeLocal());
    await scan();
    // Handoffs that never reached Send before the agent stopped (created,
    // or waiting for a retry whose timer died with the process): resumed
    // once, at their scheduled time. Submitted or uncertain ones never are.
    for (final r in records()) {
      if ((r['state'] != 'pending' && r['state'] != 'waiting') ||
          r['submitted'] == true) {
        continue;
      }
      final id = '${r['event_id']}';
      final at = DateTime.tryParse('${r['next_attempt_at']}');
      final wait = at == null
          ? Duration.zero
          : at.difference(DateTime.now().toUtc());
      log('Resuming undelivered handoff $id.');
      _timers[id]?.cancel();
      _timers[id] = Timer(
        wait.isNegative ? Duration.zero : wait,
        () => _chain = _chain.then((_) => _deliver(id)),
      );
    }
  }

  void _beat() => writeJson('$_dir/agent.json', {
    'pid': pid,
    'heartbeat_at': DateTime.now().toUtc().toIso8601String(),
    'conversation_url': settings.conversationUrl,
    'local': _local,
  });

  /// Checks (never wakes) whether the session and Chrome could take a
  /// handoff now, for the dashboard; then beats.
  Future<void> _observeLocal() async {
    final ch = channel;
    if (ch is SessionAware) {
      try {
        _local = {
          ...await (ch as SessionAware).observe(),
          'checked_at': DateTime.now().toUtc().toIso8601String(),
        };
      } catch (e) {
        _local = {
          'available': false,
          'reason': 'session check failed: $e',
          'kind': 'error',
          'checked_at': DateTime.now().toUtc().toIso8601String(),
        };
      }
    }
    _logSession();
    if (!_stopped) _beat();
  }

  String? _lastSessionKind;

  /// Appends each change of local availability (locked, unlocked, Chrome
  /// closed, ...) to `session_log.jsonl`: evidence of what the Mac's state
  /// was while scheduled tasks kept development going.
  void _logSession() {
    final local = _local ?? const {};
    final kind =
        '${local['available'] == true ? 'available' : local['kind'] ?? 'unavailable'}';
    if (kind == _lastSessionKind) return;
    _lastSessionKind = kind;
    try {
      File('$_dir/session_log.jsonl')
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          '${jsonEncode({'at': DateTime.now().toUtc().toIso8601String(), 'state': kind, 'reason': ?local['reason']})}\n',
          mode: FileMode.append,
        );
    } catch (_) {}
  }

  /// Delivers every handoff that has not begun to [url] from now on. A
  /// delivery already in progress, submitted or uncertain handoffs are
  /// never redone. Returns whether anything changed.
  bool useConversationUrl(String url) {
    if (url == settings.conversationUrl || !HandoffSettings.validUrl(url)) {
      return false;
    }
    final old = settings.conversationUrl;
    settings = settings.withUrl(url);
    final ch = channel;
    if (ch is ChromeChat) ch.conversationUrl = url;
    log('ChatGPT conversation changed: $old → $url (no restart needed).');
    if (!_stopped) _beat();
    return true;
  }

  Timer? _configWatch;

  /// Follows `chatgpt_handoff.conversation_url` in [configPath] (checked
  /// every [every]); an invalid value is reported and ignored.
  void watchConfig(
    String configPath, {
    Duration every = const Duration(seconds: 2),
  }) {
    DateTime? seen;
    _configWatch?.cancel();
    _configWatch = Timer.periodic(every, (_) {
      final f = File(configPath);
      if (!f.existsSync()) return;
      final m = f.lastModifiedSync();
      if (m == seen) return;
      seen = m;
      try {
        final j = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
        final url = (j['chatgpt_handoff'] as Map?)?['conversation_url'];
        if (url is String && !HandoffSettings.validUrl(url)) {
          log('Ignoring an invalid conversation URL in the config: $url');
        } else if (url is String) {
          useConversationUrl(url);
        }
      } catch (_) {
        // Mid-edit or unreadable: try again on the next change.
        seen = null;
      }
    });
  }

  Future<void> stop() async {
    _stopped = true;
    _configWatch?.cancel();
    _debounce?.cancel();
    _heartbeat?.cancel();
    _observe?.cancel();
    for (final t in _timers.values) {
      t.cancel();
    }
    for (final w in _watches) {
      await w.cancel();
    }
    await _chain;
    File('$_dir/agent.json').deleteSync();
  }

  /// One pass over new completion events and open handoffs; serialized so
  /// two passes never deliver at the same time.
  Future<void> scan() => _chain = _chain
      .then((_) async {
        if (_stopped) return;
        await _retryRequests();
        for (final ev in _events()) {
          await _consider(ev);
        }
        for (final r in records()) {
          _supersedeIfObsolete(r);
        }
        for (final r in records()) {
          if (!_finalStates.contains(r['state'])) {
            await _advance(r);
          } else if (r['state'] == 'held' && r['resumable'] == true) {
            await _resumeHeld(r);
          }
        }
      })
      .catchError((Object e) {
        log('Handoff scan failed: $e');
      });

  List<Map<String, Object?>> _events() {
    final d = Directory('$stateDir/completion_events');
    if (!d.existsSync()) return [];
    return [
      for (final f in d.listSync().whereType<File>())
        if (f.path.endsWith('.json')) readJson(f.path),
    ]..sort((a, b) => '${a['created_at']}'.compareTo('${b['created_at']}'));
  }

  Map<String, Object?> _meta(String executionId) =>
      readJson('$stateDir/executions/$executionId/meta.json');
  Map<String, Object?> _completion(String executionId) =>
      readJson('$stateDir/executions/$executionId/completion.json');
  String _automation(String projectId) =>
      '${readJson('$stateDir/automation/$projectId.json')['state'] ?? 'enabled'}';

  Future<void> _consider(Map<String, Object?> ev) async {
    final c = control;
    if (c['enabled'] != true) return;
    final eventId = ev['event_id'] as String?;
    final exec = ev['execution_id'] as String?;
    final project = ev['project_id'] as String?;
    if (eventId == null || exec == null || project == null) return;
    if (!settings.serves(project)) return; // Not this conversation's project.
    // Only completions after the user enabled the handoff.
    if ('${ev['created_at']}'.compareTo('${c['enabled_at']}') < 0) return;
    if (record(eventId) != null) return;
    // One handoff per execution (a test event may repeat an execution).
    if (ev['test'] != true &&
        records().any((r) => r['execution_id'] == exec && r['test'] != true)) {
      return;
    }
    // Only after the bridge finalized the execution's evidence.
    final completion = _completion(exec);
    final finalized =
        (completion['verification'] as Map?)?['evidence_finalized'] == true;
    final meta = _meta(exec);
    final terminal = const {
      'completed',
      'failed',
      'cancelled',
    }.contains(meta['state']);
    if (!terminal || completion.isEmpty) return; // Not ready yet; next event.
    final base = <String, Object?>{
      'event_id': eventId,
      'execution_id': exec,
      'project_id': project,
      'test': ev['test'] == true,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'outcome': meta['state'],
      'evidence_finalized': finalized,
      'attempts': 0,
    };
    String? hold;
    // Pause and Stop control autonomous continuation only: a finished
    // execution is still delivered for independent review (the reviewer is
    // told by get_pending_handoff that nothing may be started).
    final automation = _automation(project);
    final handled = _handledBy(exec, '${completion['recorded_at']}');
    if (!finalized && meta['state'] == 'completed') {
      hold = 'evidence was not finalized';
    } else if (handled != null && ev['test'] != true) {
      // A backlog after the agent was down: ChatGPT already handled it.
      hold = 'already handled in ChatGPT ($handled)';
    } else if (ev['test'] != true) {
      final obsolete = _requestObsolete(project, exec);
      if (obsolete != null) {
        if (_create({
          ...base,
          'state': 'superseded',
          'reason': obsolete,
          'superseded_at': DateTime.now().toUtc().toIso8601String(),
        })) {
          log('Handoff $eventId superseded, not sent: $obsolete.');
        }
        return;
      }
    }
    if (hold != null) {
      if (_create({
        ...base,
        'state': 'held',
        'reason': hold,
        if (automation != 'enabled') 'resumable': true,
        if (handled != null) ..._handledFields(exec, handled),
      })) {
        log('Handoff $eventId held: $hold.');
      }
      return;
    }
    if (!_create({...base, 'state': 'pending'})) return;
    log('Handoff $eventId created for $exec.');
    await _deliver(eventId);
  }

  /// How ChatGPT already handled [exec] (a recorded review after it
  /// finished, or a successor execution), or null.
  String? _handledBy(String exec, String finishedAt) {
    final review = (_completion(exec)['review'] as Map?) ?? const {};
    if ((review['status'] == 'reviewed' ||
            review['status'] == 'needs_correction') &&
        '${review['at']}'.compareTo(finishedAt) >= 0) {
      return 'review recorded: ${review['status']}';
    }
    final d = Directory('$stateDir/executions');
    if (d.existsSync()) {
      for (final x in d.listSync().whereType<Directory>()) {
        final m = readJson('${x.path}/meta.json');
        if (m['follows_execution_id'] == exec) return 'continued as ${m['id']}';
      }
    }
    return null;
  }

  Future<void> _deliver(String eventId) async {
    final r = record(eventId);
    if (r == null || (r['state'] != 'pending' && r['state'] != 'waiting')) {
      return;
    }
    if (r['submitted'] == true) return; // Never twice.
    if (_stopped) return;
    final exec = '${r['execution_id']}';
    final test = r['test'] == true;
    // ChatGPT may have handled it meanwhile (e.g. while the agent was down).
    final handled = test
        ? null
        : _handledBy(exec, '${_completion(exec)['recorded_at']}');
    // A review recorded by the scheduled task while this notification
    // waited: the user has not seen it in the conversation yet, so the one
    // notification becomes a report of that review (never a second review
    // request). A conversation's own review, or a successor, needs none.
    // The same holds for the MCP Events automation: it reviews in its own
    // ChatGPT chat, never in this conversation, so its outcome (and any
    // approval it requires) is reported here as well. Reviewing and
    // reporting stay separate: the review happened once, elsewhere.
    final reviewed = (claims.read(exec)['reviewed'] as Map?) ?? const {};
    final report =
        handled != null &&
        handled.startsWith('review recorded') &&
        _reportsElsewhere.contains(reviewed['holder']) &&
        '${reviewed['at']}'.compareTo('${r['created_at']}') > 0;
    // A report only while it is the project's current, actionable state:
    // never a replay of history (2026-10-29: 23 reports of cloud reviews,
    // each already continued, queued while the displays slept).
    final obsolete = report ? _reportObsolete(r, exec) : null;
    if (obsolete != null) {
      _save({
        ...r,
        ..._owed(eventId),
        'state': 'superseded',
        'reason': obsolete,
        'superseded_at': DateTime.now().toUtc().toIso8601String(),
        'awaiting_cloud_review': null,
        'claim_wait': null,
        'next_attempt_at': null,
        ..._handledFields(exec, handled!),
      });
      log('Handoff $eventId superseded, not sent: $obsolete.');
      return;
    }
    if (handled != null && !report) {
      _save({
        ...r,
        'state': 'held',
        'reason': 'already handled in ChatGPT ($handled)',
        'awaiting_cloud_review': null,
        'claim_wait': null,
        ..._handledFields(exec, handled),
      });
      return;
    }
    final c = control;
    // Automation Pause/Stop never holds a review request: they control
    // continuation, not review. Only the handoff's own switch does.
    if (c['enabled'] != true) {
      // Holding it: its review is free for another path meanwhile.
      if (!test) {
        claims.release(
          exec,
          'handoff held (disabled)',
          holder: ReviewClaims.local,
        );
      }
      _save({...r, 'state': 'held', 'reason': 'handoff was disabled'});
      return;
    }
    // The session first: nothing is touched (and nothing counts as an
    // attempt) while the screen is locked or the displays sleep.
    final ch = channel;
    if (ch is SessionAware) {
      final blocked = await (ch as SessionAware).unavailable();
      if (blocked != null) return _waitForSession(eventId, r, blocked);
    }
    // The local path takes the review atomically. Its own claim simply
    // continues; a conversation or scheduled task that holds it keeps it
    // unless it made no progress over a whole check interval, and is then
    // fenced out by the new generation.
    // A report needs no claim (the review is recorded).
    int? token;
    // A completion that went to the project's MCP Events subscription is
    // reviewed by its event-triggered task, which reports in its own chat:
    // the local path delivers no second review request. It takes the
    // review only once it has seen no review progress between two of its
    // checks a cloud-check interval apart (a task that never ran).
    if (!test &&
        !report &&
        claims.eventPathExpected(exec, '${r['project_id']}') &&
        claims.deferToEventTask(
          exec,
          ReviewClaims.localAgent,
          spacing: settings.cloudCheckInterval,
        )) {
      return _waitForEventTask(eventId, r);
    }
    if (!test && !report) {
      final got = claims.claim(
        exec,
        ReviewClaims.local,
        observer: ReviewClaims.localAgent,
        eventId: eventId,
        observeSpacing: settings.cloudCheckInterval,
        owner: {'event_id': eventId, 'pid': pid},
      );
      if (!got.granted) return _waitForClaim(eventId, r, got.claim);
      token = got.token;
      if (got.tookOver) log('Handoff $eventId: ${_lastNote(got.claim)}.');
    }

    final attempts = ((r['attempts'] as int?) ?? 0) + 1;
    _save({
      ...r,
      'state': 'delivering',
      'session_wait_since': null,
      'awaiting_cloud_review': null,
      'claim_wait': null,
      'attempts': attempts,
      'review_token': token,
      'notification': report ? 'report' : 'review',
      'conversation_url': settings.conversationUrl,
    });
    final decision = report ? _openDecision('${r['project_id']}', exec) : null;
    final successor = report ? _successorOf(exec) : null;
    if (report) {
      // The notification obligation, durable before anything is sent: what
      // is reported, and the approval it carries (stable ids, so a retry
      // never becomes a second, different request).
      _save({
        ...?record(eventId),
        'report_of': {
          'reviewed_by': reviewed['holder'],
          'reviewed_at': reviewed['at'],
          'review': (_completion(exec)['review'] as Map?)?['status'],
          'decision_id': decision?['id'],
          'successor': successor,
        },
      });
    }
    final message = _message(
      r,
      report: report,
      token: token,
      decision: decision,
      successor: successor,
    );
    // Recorded before it is entered: whatever of it stays in the composer
    // is recognized as the Bridge's own.
    _recordOwnText(textDigest(message), {
      'kind': report ? 'report' : 'review_request',
      'event_id': eventId,
      'execution_id': exec,
      'chars': message.length,
    });
    if (ch is ChromeChat) ch.ownDigests = ownTexts.keys.toSet();
    // ChatGPT may act on the message within seconds, while the helper is
    // still confirming it: responses are measured from this moment.
    _save({
      ...?record(eventId),
      'sent_at': DateTime.now().toUtc().toIso8601String(),
    });
    // Re-checked by the channel immediately before Send.
    if (ch is ChromeChat) {
      ch.beforeSubmit = () async =>
          _stillWanted(eventId, exec, token: token, report: report);
    }
    DeliveryResult result;
    try {
      result = await channel.deliver(message, eventId, '${r['project_id']}');
    } catch (e) {
      // Nothing was confirmed submitted by the helper: retried later.
      result = DeliveryResult(
        submitted: false,
        retryable: true,
        error: 'delivery error: $e',
      );
    }
    final restore = ch is ChromeChat ? ch.lastRestore : null;
    if (restore != null) _save({...?record(eventId), 'restore': restore});
    final left = result.ownTextLeft;
    if (left != null) {
      _recordOwnText(left, {
        'kind': 'left_by_failed_attempt',
        'event_id': eventId,
        'execution_id': exec,
      });
    }
    if (result.alreadyPosted) {
      // The composer held this very message while its marker was already
      // in the conversation: it may have been posted, so it is never
      // resent automatically; the owner reconciles it.
      _save({
        ...?record(eventId),
        'state': 'uncertain',
        'attempts': attempts,
        'error': result.error,
        'note':
            'Possibly already posted; not resent. Reconcile: ./bridge '
            'chatgpt-handoff reconcile $eventId sent|not-sent',
      });
      log('Handoff $eventId uncertain (${result.error}).');
      return;
    }
    if (result.submitted) {
      _save({
        ...?record(eventId),
        'state': 'delivered',
        'attempts': attempts,
        'submitted': true,
        'submitted_at': DateTime.now().toUtc().toIso8601String(),
        'message_confirmed': result.confirmed,
        'response_finished': result.responseFinished,
        'error': result.error,
        'next_attempt_at': null,
        'needs_attention': null,
        'message_chars': message.length,
        'method': result.method,
        'superseded_own_text': result.superseded,
        'checks': result.checks,
      });
      final cc = control;
      writeJson(_controlPath, {
        ...cc,
        'delivered': ((cc['delivered'] as int?) ?? 0) + 1,
      });
      log(
        'Handoff $eventId delivered${result.confirmed ? '' : ' (message not confirmed)'}.',
      );
      return;
    }
    // Not sent: this handoff keeps its claim (its retries are not review
    // progress, so a scheduled task can still take over a delivery that
    // keeps failing, fenced).
    // Chrome is not running: the local path waits, no attempt counted.
    if (result.localUnavailable) {
      return _waitForSession(eventId, {
        ...r,
        ..._owed(eventId),
        'attempts': attempts - 1,
      }, 'Chrome is not running; the handoff waits until it is');
    }
    // The session became unavailable during the attempt (screen saver,
    // lock, display sleep): wait for it instead of counting a failure.
    if (ch is SessionAware) {
      final blocked = await (ch as SessionAware).unavailable();
      if (blocked != null) {
        return _waitForSession(eventId, {
          ...r,
          ..._owed(eventId),
          'attempts': attempts - 1,
        }, blocked);
      }
    }
    // Every other outcome is retried with backoff, without a limit: the
    // completion is never given up (a missing permission is retried too,
    // so granting it is enough; it is flagged for the user meanwhile).
    final wait = retryDelays[min(attempts, retryDelays.length) - 1];
    // A draft in the composer is the owner's: never overwritten. Only they
    // can clear it, so they are told once per handoff (on this Mac).
    // Only text without an exact match among the Bridge's own messages.
    final draft = result.checks.any(
      (c) =>
          c['check'] == 'composer_empty' &&
          c['pass'] == false &&
          '${c['evidence']}'.startsWith('contains a draft'),
    );
    final tell = draft && r['draft_notified_at'] == null && !test;
    _save({
      ...r,
      ..._owed(eventId),
      'state': 'waiting',
      'attempts': attempts,
      'error': result.error,
      'checks': result.checks,
      'needs_attention': result.retryable ? null : result.error,
      'awaiting_cloud_review': !test,
      'next_attempt_at': DateTime.now().toUtc().add(wait).toIso8601String(),
      if (tell) 'draft_notified_at': DateTime.now().toUtc().toIso8601String(),
    });
    if (tell && notify != null) {
      unawaited(
        notify!(
          'AI Bridge: review handoff waiting',
          'The Bridge\'s ChatGPT window holds text that is not one of the '
              'Bridge\'s own messages; it is never overwritten or sent. Send or '
              'clear it, and the handoff of ${r['execution_id']} goes out at '
              'the next retry (the cloud review and its report in the Work '
              'chat do not wait for it).',
        ).catchError((Object e) => log('Draft notice failed: $e')),
      );
    }
    log(
      'Handoff $eventId not delivered (${result.error}); retry in '
      '${wait.inMinutes > 0 ? '${wait.inMinutes} min' : '${wait.inSeconds} s'}.',
    );
    _later(eventId, wait);
  }

  /// The one message for record [r]: a report of a review made elsewhere,
  /// or the review request (with the claim generation [token]).
  String _message(
    Map<String, Object?> r, {
    required bool report,
    int? token,
    Map<String, Object?>? decision,
    String? successor,
    bool dated = true,
  }) {
    final eventId = '${r['event_id']}';
    final exec = '${r['execution_id']}';
    final test = r['test'] == true;
    final meta = _meta(exec);
    // The run's recorded finish dates the message (2026-11-25); [dated] false rebuilds the older, undated form.
    final finishedAt = dated ? DateTime.tryParse('${meta['finished_at']}')?.toUtc() : null;
    final reviewed = (claims.read(exec)['reviewed'] as Map?) ?? const {};
    return report
        ? reportMessage(
            eventId: eventId,
            projectId: '${r['project_id']}',
            executionId: exec,
            outcome: '${meta['state']}',
            exitCode: meta['exit_code'],
            test: test,
            reviewedBy: reviewed['holder'] == ReviewClaims.eventTask
                ? 'the MCP Events automation in its own ChatGPT chat (not '
                      'this conversation)'
                : 'the scheduled task while I was away',
            review: _reviewLine(exec),
            decision: decision,
            successor: successor,
            finishedAt: finishedAt,
          )
        : handoffMessage(
            eventId: eventId,
            projectId: '${r['project_id']}',
            executionId: exec,
            outcome: '${meta['state']}',
            exitCode: meta['exit_code'],
            test: test,
            reviewToken: token,
            finishedAt: finishedAt,
            autonomous:
                readJson(
                  '$stateDir/autonomy/${r['project_id']}.json',
                )['enabled'] ==
                true,
          );
  }

  /// Why the notification for [eventId] must not go out any more, checked
  /// right before Send: a review was recorded or a successor started
  /// meanwhile (a report only needs no successor), or this handoff no
  /// longer holds its claim with [token].
  Future<String?> _stillWanted(
    String eventId,
    String exec, {
    required int? token,
    required bool report,
  }) async {
    final handled = _handledBy(exec, '${_completion(exec)['recorded_at']}');
    if (report) {
      final r = record(eventId);
      final obsolete = r == null ? null : _reportObsolete(r, exec);
      return obsolete == null ? null : 'superseded ($obsolete)';
    }
    if (handled != null) return 'already handled ($handled)';
    if (token == null) return null; // A test handoff takes no claim.
    final obsolete = _requestObsolete(
      '${record(eventId)?['project_id']}',
      exec,
    );
    if (obsolete != null) return 'superseded ($obsolete)';
    final c = claims.read(exec);
    if (c['state'] != 'claimed' ||
        ReviewClaims.ownerOf(c) != ReviewClaims.local ||
        c['generation'] != token) {
      return 'this handoff no longer holds the review (generation '
          '${c['generation']}, ${c['state']})';
    }
    return null;
  }

  /// Reconciles a waiting notification with the project's current state
  /// (on every scan: a review, a successor or a decision recorded
  /// anywhere): a report that is no longer actionable is marked
  /// superseded, without any delivery attempt. The record stays.
  void _supersedeIfObsolete(Map<String, Object?> r) {
    if (r['state'] != 'pending' && r['state'] != 'waiting') return;
    if (r['test'] == true || r['submitted'] == true) return;
    final exec = '${r['execution_id']}';
    final reviewed = (claims.read(exec)['reviewed'] as Map?) ?? const {};
    final handled = _handledBy(exec, '${_completion(exec)['recorded_at']}');
    final String? obsolete;
    if (handled == null) {
      // A review request the project has moved on from.
      obsolete = _requestObsolete('${r['project_id']}', exec);
    } else if (_reportsElsewhere.contains(reviewed['holder'])) {
      obsolete = _reportObsolete(r, exec);
    } else {
      return;
    }
    if (obsolete == null) return;
    final id = '${r['event_id']}';
    _timers.remove(id)?.cancel();
    _save({
      ...r,
      'state': 'superseded',
      'reason': obsolete,
      'superseded_at': DateTime.now().toUtc().toIso8601String(),
      'awaiting_cloud_review': null,
      'claim_wait': null,
      'next_attempt_at': null,
      if (handled != null) ..._handledFields(exec, handled),
    });
    log('Handoff $id superseded, not sent: $obsolete.');
  }

  /// Why the report of [exec]'s review (made elsewhere) is no longer
  /// actionable, or null while it is the project's current state. A
  /// pending owner decision on [exec] keeps it actionable. Otherwise it is
  /// history once [exec] has a successor or a newer execution finished,
  /// and a duplicate once the cloud run recorded its own report in the
  /// Work chat (record_owner_report).
  String? _reportObsolete(Map<String, Object?> r, String exec) {
    final projectId = '${r['project_id']}';
    if (_openDecision(projectId, exec) != null) return null;
    final history = _historical(projectId, exec);
    if (history != null) return history;
    final posted = _completion(exec)['owner_report'] as Map?;
    if (posted != null) {
      return 'the cloud run already posted this report in its Work chat '
          '(${posted['recorded_at']})';
    }
    return null;
  }

  /// Why a review request for [exec] (no review recorded) is history, or
  /// null while it is the project's current work: it has a successor or a
  /// newer execution exists (the project moved on, as awaitingReview
  /// treats it). A pending owner decision on it keeps it current. Kept as
  /// audit, never sent: no backlog replay after the Mac wakes.
  String? _requestObsolete(String projectId, String exec) =>
      _openDecision(projectId, exec) != null
      ? null
      : _historical(projectId, exec);

  /// [exec]'s successor or a newer execution of [projectId], as a reason.
  String? _historical(String projectId, String exec) {
    final successor = _successorOf(exec);
    if (successor != null) return 'already continued as $successor';
    final created = '${_meta(exec)['created_at'] ?? ''}';
    final d = Directory('$stateDir/executions');
    if (d.existsSync()) {
      for (final x in d.listSync().whereType<Directory>()) {
        final m = readJson('${x.path}/meta.json');
        if (m['project_id'] == projectId &&
            m['id'] != exec &&
            '${m['created_at'] ?? ''}'.compareTo(created) > 0) {
          return 'a newer execution exists (${m['id']})';
        }
      }
    }
    return null;
  }

  /// What the attempt recorded about the notification it owes (kind, the
  /// review and approval it reports, the claim generation): kept when the
  /// attempt does not go through, so the obligation stays visible.
  Map<String, Object?> _owed(String eventId) {
    final c = record(eventId) ?? const {};
    return {
      for (final k in const ['notification', 'report_of', 'review_token'])
        if (c.containsKey(k)) k: c[k],
    };
  }

  /// Records the digests of the messages the Bridge generated for its
  /// earlier handoffs (deterministically regenerated from their records:
  /// every claim generation, with and without autonomy, and the report of
  /// a review made elsewhere), so text an older agent left in the composer
  /// is recognized as the Bridge's own by exact match.
  void _seedOwnTexts() {
    final texts = <String, Map<String, Object?>>{};
    for (final r in records()) {
      if (r['test'] == true || r['event_id'] == null) continue;
      final exec = '${r['execution_id']}';
      final generation = (claims.read(exec)['generation'] as int?) ?? 1;
      final meta = _meta(exec);
      for (final token in [null, for (var t = 1; t <= generation; t++) t]) {
        // Both forms are the Bridge's own: dated (2026-11-25 on) and the older undated messages already in the chat.
        for (final (auto, at) in [
          for (final auto in [true, false])
            for (final at in [null, DateTime.tryParse('${meta['finished_at']}')?.toUtc()]) (auto, at),
        ]) {
          final m = handoffMessage(
            eventId: '${r['event_id']}',
            projectId: '${r['project_id']}',
            executionId: exec,
            outcome: '${meta['state']}',
            exitCode: meta['exit_code'],
            test: false,
            reviewToken: token,
            autonomous: auto,
            finishedAt: at,
          );
          texts[textDigest(m)] = {
            'kind': 'regenerated_review_request',
            'event_id': r['event_id'],
            'execution_id': exec,
            'chars': m.length,
          };
        }
      }
      final reviewed = (claims.read(exec)['reviewed'] as Map?) ?? const {};
      if (_reportsElsewhere.contains(reviewed['holder'])) {
        for (final dated in [true, false]) {
          final m = _message(
            r,
            report: true,
            decision: _openDecision('${r['project_id']}', exec),
            successor: _successorOf(exec),
            dated: dated,
          );
          texts[textDigest(m)] = {
            'kind': 'regenerated_report',
            'event_id': r['event_id'],
            'execution_id': exec,
            'chars': m.length,
          };
        }
      }
    }
    _recordOwnTexts(texts);
  }

  void _later(String eventId, Duration wait) {
    _timers[eventId]?.cancel();
    _timers[eventId] = Timer(
      wait,
      () => _chain = _chain.then((_) => _deliver(eventId)),
    );
  }

  static String _lastNote(Map<String, Object?> claim) =>
      '${(((claim['history'] as List?) ?? const []).lastOrNull as Map?)?['note'] ?? 'claimed'}';

  /// Keeps a never-started handoff waiting while the Mac's session cannot
  /// show Chrome (or Chrome is closed); rechecked every [sessionRecheck]
  /// without counting attempts, for as long as it takes. Meanwhile the
  /// completion is discoverable as awaiting review for the scheduled task.
  void _waitForSession(String eventId, Map<String, Object?> r, String why) {
    final since =
        DateTime.tryParse('${r['session_wait_since']}') ??
        DateTime.now().toUtc();
    if (r['session_wait_since'] == null) log('Handoff $eventId waits: $why.');
    _save({
      ...r,
      'state': 'waiting',
      'error': 'Waiting: $why',
      'claim_wait': null,
      // Discoverable through get_pending_handoff: a scheduled task may
      // review it meanwhile; then it is never sent here.
      'awaiting_cloud_review': r['test'] != true,
      'session_wait_since': since.toIso8601String(),
      'next_attempt_at': DateTime.now()
          .toUtc()
          .add(sessionRecheck)
          .toIso8601String(),
    });
    _later(eventId, sessionRecheck);
  }

  /// Keeps a never-sent handoff waiting while another reviewer holds the
  /// review ([claim]); rechecked every [sessionRecheck]. A recorded review
  /// then holds it as handled; a holder that made no progress over a whole
  /// check interval is taken over (fenced) and the message goes out.
  void _waitForClaim(
    String eventId,
    Map<String, Object?> r,
    Map<String, Object?> claim,
  ) {
    final who = switch (ReviewClaims.ownerOf(claim)) {
      ReviewClaims.cloud => 'ChatGPT\'s scheduled task is reviewing it',
      ReviewClaims.chat => 'a ChatGPT conversation is reviewing it',
      _ => 'another reviewer holds it',
    };
    if (r['claim_wait'] == null) log('Handoff $eventId waits: $who.');
    _save({
      ...r,
      'state': 'waiting',
      'error':
          'Waiting: $who (generation ${claim['generation']}, since '
          '${claim['claimed_at']})',
      'claim_wait': ReviewClaims.ownerOf(claim),
      'next_attempt_at': DateTime.now()
          .toUtc()
          .add(sessionRecheck)
          .toIso8601String(),
    });
    _later(eventId, sessionRecheck);
  }

  void _waitForEventTask(String eventId, Map<String, Object?> r) {
    if (r['claim_wait'] != ReviewClaims.eventTask) {
      log('Handoff $eventId waits: the MCP Events task reviews it.');
    }
    _save({
      ...r,
      'state': 'waiting',
      'error':
          'Waiting: the completion went to the MCP Events subscription, '
          'whose task reviews it',
      'claim_wait': ReviewClaims.eventTask,
      'next_attempt_at': DateTime.now()
          .toUtc()
          .add(sessionRecheck)
          .toIso8601String(),
    });
    _later(eventId, sessionRecheck);
  }

  /// Reviewers outside the owner's conversation: their recorded outcome is
  /// reported to it once (the conversation's own review needs no report).
  static const _reportsElsewhere = {ReviewClaims.cloud, ReviewClaims.eventTask};

  /// The unresolved user decision the review of [exec] raised (from the
  /// bridge's durable decision records), or null.
  Map<String, Object?>? _openDecision(String projectId, String exec) {
    final all = readJson('$stateDir/decisions/$projectId.json')['decisions'];
    if (all is! List) return null;
    return [
      for (final d in all.cast<Map>())
        if (d['execution_id'] == exec &&
            unresolvedDecisionStates.contains(d['state']))
          d.cast<String, Object?>(),
    ].lastOrNull;
  }

  String? _successorOf(String exec) {
    final d = Directory('$stateDir/executions');
    if (!d.existsSync()) return null;
    for (final x in d.listSync().whereType<Directory>()) {
      final m = readJson('${x.path}/meta.json');
      if (m['follows_execution_id'] == exec) return '${m['id']}';
    }
    return null;
  }

  /// The recorded review in a few words: status and acceptance.
  String? _reviewLine(String exec) {
    final r = (_completion(exec)['review'] as Map?) ?? const {};
    if (r['status'] == null) return null;
    return [
      '${r['status']}',
      if (r['acceptance_met'] != null) 'acceptance_met ${r['acceptance_met']}',
      if (r['user_decision_required'] == true) 'owner decision required',
    ].join(', ');
  }

  /// Who handled [exec] instead of this handoff, for the record.
  Map<String, Object?> _handledFields(String exec, String handled) => {
    'handled': handled,
    'handled_via': switch ((claims.read(exec)['reviewed'] as Map?)?['holder']) {
      ReviewClaims.cloud => 'scheduled_task',
      ReviewClaims.eventTask => 'mcp_event',
      ReviewClaims.local || ReviewClaims.chat => 'conversation',
      _ => null,
    },
  };

  /// What ChatGPT did after the handoff, from the bridge's records only.
  /// State-based: a delivered handoff stays open (delivered, acknowledged,
  /// reviewed) until a successor exists; time never closes it.
  Future<void> _advance(Map<String, Object?> r) async {
    if (r['state'] == 'waiting' || r['state'] == 'pending') return;
    if (r['submitted'] != true) return;
    // From the moment the message was sent (older records: when the
    // handoff was created, just before sending).
    final submitted = DateTime.tryParse('${r['sent_at'] ?? r['created_at']}');
    if (submitted == null) return;
    final exec = '${r['execution_id']}';
    final ev = readJson('$stateDir/completion_events/${r['event_id']}.json');
    final completion = _completion(exec);
    bool after(Object? t) =>
        (DateTime.tryParse('$t')?.isAfter(submitted)) ?? false;
    final requests = (completion['review_requests'] as Map?) ?? const {};
    final acknowledged =
        after(ev['acknowledged_at']) ||
        after(ev['last_fetch_at']) ||
        after(requests['last_at']);
    final review = (completion['review'] as Map?) ?? const {};
    final reviewed =
        after(review['at']) &&
        (review['status'] == 'reviewed' ||
            review['status'] == 'needs_correction');
    String? next;
    final d = Directory('$stateDir/executions');
    if (d.existsSync()) {
      for (final x in d.listSync().whereType<Directory>()) {
        final m = readJson('${x.path}/meta.json');
        if (m['follows_execution_id'] == exec && after(m['created_at'])) {
          next = '${m['id']}';
        }
      }
    }
    final project = '${r['project_id']}';
    final automation = _automation(project);
    final batch = readJson('$stateDir/batches/$project.json');
    final blocked = automation != 'enabled'
        ? 'automation is $automation'
        : (batch.isNotEmpty &&
                  batch['status'] != 'active' &&
                  batch['status'] != 'ended'
              ? 'batch ${batch['status']}: ${batch['stop_reason']}'
              : null);
    final u = {...r};
    if (acknowledged) {
      u['acknowledged_at'] ??= DateTime.now().toUtc().toIso8601String();
    }
    if (reviewed) {
      u['review'] = {'status': review['status'], 'at': review['at']};
    }
    u['blocked_reason'] = blocked;
    if (next != null) {
      u
        ..['state'] = 'continued'
        ..['next_execution_id'] = next;
    } else {
      u['state'] = reviewed
          ? 'reviewed'
          : (acknowledged ? 'acknowledged' : 'delivered');
    }
    if (jsonEncode({...u}..remove('updated_at')) !=
        jsonEncode({...r}..remove('updated_at'))) {
      _save(u);
      log(
        'Handoff ${r['event_id']}: ${u['state']}'
        '${next == null ? '' : ' → $next'}'
        '${blocked == null ? '' : ' (blocked: $blocked)'}',
      );
    }
  }

  /// A handoff held only because the user paused or stopped automation
  /// goes out once automation is enabled again (unless it was handled).
  Future<void> _resumeHeld(Map<String, Object?> r) async {
    if (r['resumable'] != true || control['enabled'] != true) return;
    if (_automation('${r['project_id']}') != 'enabled') return;
    _save({...r, 'state': 'pending', 'reason': null, 'resumable': null});
    log('Handoff ${r['event_id']}: automation enabled again; resuming.');
    await _deliver('${r['event_id']}');
  }

  /// Manual retry of a handoff that was never submitted (held or failed).
  Future<Map<String, Object?>?> retry(String eventId) async {
    await (_chain = _chain.then((_) => _retryNow(eventId)));
    return record(eventId);
  }

  /// One manual retry of a handoff that was never submitted (failed, held
  /// or waiting). Never for a submitted or uncertain one; [_deliver]
  /// re-checks that ChatGPT has not already reviewed or continued it.
  Future<void> _retryNow(String eventId) async {
    final r = record(eventId);
    if (r == null || r['submitted'] == true) return;
    if (!const {'held', 'failed', 'waiting'}.contains(r['state'])) return;
    _save({
      ...r,
      'state': 'pending',
      'reason': null,
      'error': null,
      'resumable': null,
      'retried_at': DateTime.now().toUtc().toIso8601String(),
    });
    log('Retrying handoff $eventId on request.');
    await _deliver(eventId);
  }

  /// The user's answer for an `uncertain` handoff (the agent stopped while
  /// sending, so it may or may not be in the conversation): `sent` tracks
  /// it as delivered, `not-sent` delivers it once. Only the user can tell.
  Future<Map<String, Object?>?> reconcile(String eventId, bool sent) async {
    await (_chain = _chain.then((_) async {
      final r = record(eventId);
      if (r == null || r['state'] != 'uncertain') return;
      final at = DateTime.now().toUtc().toIso8601String();
      if (sent) {
        _save({
          ...r,
          'state': 'delivered',
          'submitted': true,
          'submitted_at': r['sent_at'] ?? at,
          'reconciled': {'by': 'user', 'answer': 'sent', 'at': at},
        });
        await _advance(record(eventId)!);
      } else {
        _save({
          ...r,
          'state': 'pending',
          'reconciled': {'by': 'user', 'answer': 'not sent', 'at': at},
        });
        log('Handoff $eventId: the user confirmed it was not sent.');
        // Owed again, as the project stands now: history is superseded,
        // never sent late.
        _supersedeIfObsolete(record(eventId)!);
        await _deliver(eventId);
      }
    }));
    return record(eventId);
  }

  /// Where `chatgpt-handoff retry` (and `reconcile`) file requests for a
  /// running agent, so they run under the agent's lock and permissions.
  static String requestPath(
    String stateDir,
    String eventId, [
    String kind = 'retry',
  ]) => '$stateDir/chatgpt_handoff/requests/$eventId.$kind';

  Future<void> _retryRequests() async {
    final d = Directory('$stateDir/chatgpt_handoff/requests');
    if (!d.existsSync()) return;
    for (final f in d.listSync().whereType<File>()) {
      final name = f.uri.pathSegments.last;
      final dot = name.lastIndexOf('.');
      if (dot < 0) continue;
      final id = name.substring(0, dot);
      final kind = name.substring(dot + 1);
      if (!const {'retry', 'sent', 'not-sent'}.contains(kind)) continue;
      f.deleteSync();
      if (!RegExp(r'^evt-[A-Za-z0-9_-]+$').hasMatch(id)) continue;
      switch (kind) {
        case 'retry':
          await _retryNow(id);
        case 'sent':
          await reconcile(id, true);
        case 'not-sent':
          await reconcile(id, false);
      }
    }
  }
}
