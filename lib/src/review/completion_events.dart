import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../execution/execution.dart';
import '../log.dart';
import '../security/redact.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'bridge_constants.dart';

/// Delivery states of a completion event (kept apart from the execution's
/// own state).
const eventStates = ['pending', 'published', 'acknowledged', 'failed'];

/// How the GitHub adapter signals a completion. Which of these actually
/// triggers a ChatGPT event-triggered task must be verified (an event is
/// "acknowledged" only when ChatGPT fetches it through MCP).
const githubModes = ['pr_opened', 'pr_comment', 'pr_commit'];

/// Refuses a repository that is the git remote of a configured project:
/// completion events go to a dedicated automation repository, never next
/// to project source.
Future<String?> repoConflict(BridgeConfig config, String repo) async {
  final want = repo.toLowerCase();
  for (final p in config.projects) {
    final r = await Process.run('git', ['-C', p.path, 'remote', '-v']);
    for (final line in '${r.stdout}'.toLowerCase().split('\n')) {
      final m = RegExp(
        r'github\.com[:/]([\w.-]+/[\w.-]+?)(?:\.git)?\s',
      ).firstMatch('$line ');
      if (m != null && m[1] == want) {
        return '$repo is the git remote of project ${p.id}; use a dedicated '
            'automation repository.';
      }
    }
  }
  return null;
}

/// Stable, persistent id of the completion event of one execution.
String eventIdFor(String executionId) => 'evt-$executionId';

final _eventId = RegExp(r'^evt-(test-)?[A-Za-z0-9_]+$');

class GithubSettings {
  GithubSettings({
    required this.repo,
    this.mode = 'pr_opened',
    this.baseBranch,
    this.prNumber,
    this.closeAfterAck = false,
    this.allowPublicRepo = false,
    this.gh = 'gh',
    this.excludeProjects = const {},
  });

  /// Projects whose completions are never published to GitHub (local
  /// events only), e.g. an isolated self-test project.
  final Set<String> excludeProjects;

  /// "owner/name" of a dedicated automation repository.
  final String repo;
  final String mode;
  final String? baseBranch;

  /// Standing pull request for the pr_comment and pr_commit modes.
  final int? prNumber;
  final bool closeAfterAck;
  final bool allowPublicRepo;

  /// The GitHub CLI (its own login is used; the bridge holds no token).
  final String gh;

  static GithubSettings? fromJson(Map<String, dynamic>? j) {
    if (j == null || j['enabled'] != true) return null;
    final repo = j['repo'] as String?;
    if (repo == null || !RegExp(r'^[\w.-]+/[\w.-]+$').hasMatch(repo)) {
      throw ArgumentError('github_events.repo must be "owner/name".');
    }
    final mode = j['mode'] as String? ?? 'pr_opened';
    if (!githubModes.contains(mode)) {
      throw ArgumentError('github_events.mode must be one of $githubModes.');
    }
    final pr = (j['pr_number'] as num?)?.toInt();
    if (mode != 'pr_opened' && pr == null) {
      throw ArgumentError('github_events.mode "$mode" needs pr_number.');
    }
    return GithubSettings(
      repo: repo,
      mode: mode,
      baseBranch: j['base_branch'] as String?,
      prNumber: pr,
      closeAfterAck: j['close_after_ack'] == true,
      allowPublicRepo: j['allow_public_repo'] == true,
      gh: j['gh'] as String? ?? 'gh',
      excludeProjects: {
        for (final x in (j['exclude_projects'] as List?) ?? const []) '$x',
      },
    );
  }
}

class GithubError implements Exception {
  GithubError(this.message, {required this.transient});
  final String message;
  final bool transient;
  @override
  String toString() => message;
}

/// Thin `gh api` wrapper. Arguments are passed as argv (no shell), and
/// errors are classified as transient (retry) or permanent.
class GithubClient {
  GithubClient(this.settings);

  final GithubSettings settings;

  Future<Object?> api(List<String> args) async {
    final ProcessResult r;
    try {
      r = await Process.run(settings.gh, [
        'api',
        ...args,
      ]).timeout(const Duration(seconds: 60));
    } on TimeoutException {
      throw GithubError('GitHub request timed out.', transient: true);
    } on ProcessException catch (e) {
      throw GithubError(
        'Cannot run ${settings.gh}: ${e.message}',
        transient: false,
      );
    }
    if (r.exitCode != 0) {
      final err = redact('${r.stderr}${r.stdout}'.trim());
      final status = RegExp(r'HTTP (\d{3})').firstMatch(err)?[1];
      final permanent =
          status == '401' ||
          status == '404' ||
          (status == '403' && !err.contains('rate limit')) ||
          (status == '422' && !err.contains('already exists'));
      throw GithubError(
        'GitHub ${status ?? 'request'} failed: ${err.length > 300 ? err.substring(0, 300) : err}',
        transient: !permanent && status != '422',
      );
    }
    final out = '${r.stdout}'.trim();
    return out.isEmpty ? null : jsonDecode(out);
  }

  bool _exists(GithubError e) =>
      e.message.contains('422') && e.message.contains('already exists');

  /// Read-only check: the repository exists, is private (unless allowed),
  /// and the CLI's login may push to it.
  Future<Map<String, Object?>> check() async {
    final r = await api(['repos/${settings.repo}']) as Map;
    final private = r['private'] == true;
    final push = (r['permissions'] as Map?)?['push'] == true;
    return {
      'repo': settings.repo,
      'private': private,
      'can_push': push,
      'default_branch': r['default_branch'],
      'ok': (private || settings.allowPublicRepo) && push,
      if (!private && !settings.allowPublicRepo)
        'problem':
            'The repository is public; use a private one (or set allow_public_repo).',
      if (!push) 'problem': 'The gh login cannot push to this repository.',
    };
  }

  /// Publishes [payload] once. Each step first looks for what an earlier,
  /// interrupted attempt may already have created (same event id), so a
  /// retry never duplicates a pull request, comment or commit.
  Future<Map<String, Object?>> publish(
    String eventId,
    Map<String, Object?> payload,
    String title,
    String body, {
    bool Function()? cancelled,
  }) async {
    // Stop between API calls once the owner shut down (a later delivery
    // picks the event up again through the idempotency checks).
    Future<Object?> api(List<String> args) {
      if (cancelled?.call() ?? false) {
        throw GithubError(
          'Delivery cancelled (shutting down).',
          transient: true,
        );
      }
      return this.api(args);
    }

    final repo = settings.repo;
    final file = 'events/$eventId.json';
    final content = base64.encode(
      utf8.encode(const JsonEncoder.withIndent('  ').convert(payload)),
    );
    final marker = '<!-- bridge-event: $eventId -->';
    switch (settings.mode) {
      case 'pr_opened':
        final branch = 'bridge-events/$eventId';
        final base =
            settings.baseBranch ??
            ((await api(['repos/$repo']) as Map)['default_branch'] as String);
        final owner = repo.split('/').first;
        final existing =
            await api(['repos/$repo/pulls?head=$owner:$branch&state=all'])
                as List;
        if (existing.isNotEmpty) {
          final pr = existing.first as Map;
          return {
            'pr_number': pr['number'],
            'url': pr['html_url'],
            'reused': true,
          };
        }
        final sha =
            ((await api(['repos/$repo/git/ref/heads/$base']) as Map)['object']
                as Map)['sha'];
        try {
          await api([
            '-X',
            'POST',
            'repos/$repo/git/refs',
            '-f',
            'ref=refs/heads/$branch',
            '-f',
            'sha=$sha',
          ]);
        } on GithubError catch (e) {
          if (!_exists(e)) rethrow;
        }
        await _putFile(file, content, branch, eventId);
        final pr =
            await api([
                  '-X',
                  'POST',
                  'repos/$repo/pulls',
                  '-f',
                  'title=$title',
                  '-f',
                  'head=$branch',
                  '-f',
                  'base=$base',
                  '-f',
                  'body=$body\n\n$marker',
                ])
                as Map;
        return {'pr_number': pr['number'], 'url': pr['html_url']};
      case 'pr_comment':
        final n = settings.prNumber!;
        final comments =
            await api(['--paginate', 'repos/$repo/issues/$n/comments']) as List;
        for (final c in comments.cast<Map>()) {
          if ('${c['body']}'.contains(marker)) {
            return {'pr_number': n, 'url': c['html_url'], 'reused': true};
          }
        }
        final c =
            await api([
                  '-X',
                  'POST',
                  'repos/$repo/issues/$n/comments',
                  '-f',
                  'body=**$title**\n\n$body\n\n$marker',
                ])
                as Map;
        return {'pr_number': n, 'url': c['html_url']};
      case 'pr_commit':
        final n = settings.prNumber!;
        final pr = await api(['repos/$repo/pulls/$n']) as Map;
        final branch = (pr['head'] as Map)['ref'] as String;
        final reused = !await _putFile(file, content, branch, eventId);
        return {'pr_number': n, 'url': pr['html_url'], 'reused': reused};
    }
    throw GithubError('Unknown mode ${settings.mode}', transient: false);
  }

  /// Creates [path] on [branch]; false when it already exists.
  Future<bool> _putFile(
    String path,
    String content,
    String branch,
    String eventId,
  ) async {
    try {
      await api(['repos/${settings.repo}/contents/$path?ref=$branch']);
      return false; // Already there from an earlier attempt.
    } on GithubError catch (e) {
      if (!e.message.contains('404')) rethrow;
    }
    await api([
      '-X',
      'PUT',
      'repos/${settings.repo}/contents/$path',
      '-f',
      'message=Bridge completion event $eventId',
      '-f',
      'content=$content',
      '-f',
      'branch=$branch',
    ]);
    return true;
  }

  Future<void> closePr(int number) async {
    await api([
      '-X',
      'PATCH',
      'repos/${settings.repo}/pulls/$number',
      '-f',
      'state=closed',
    ]);
  }
}

/// A persistent queue of completion events: one file per event under
/// `state/completion_events/`, written atomically. Events are created by
/// the completion monitor (event-driven, after evidence is finalized),
/// delivered at once, retried with backoff only after a failed delivery,
/// and acknowledged when ChatGPT fetches them through MCP. Delivery state
/// never changes the execution's state.
class CompletionEventQueue {
  CompletionEventQueue(
    this.stateDir, {
    required this.lookup,
    this.github,
    required this.payloadOf,
    this.suppressExternal,
    this.backoff = const [
      Duration(seconds: 30),
      Duration(minutes: 2),
      Duration(minutes: 10),
      Duration(minutes: 30),
      Duration(hours: 1),
      Duration(hours: 2),
      Duration(hours: 4),
    ],
  });

  final String stateDir;

  /// Finds an execution by id (the manager in the bridge; the persisted
  /// record in the CLI, which must never adopt running tasks).
  final Execution? Function(String id) lookup;
  final GithubClient? github;

  /// The sanitized payload of an execution's event (counts and states).
  final Future<Map<String, Object?>> Function(Execution e, String eventId)
  payloadOf;
  final List<Duration> backoff;

  /// True for a project whose supervisor is Claude: its completion events
  /// are kept locally and never published to GitHub.
  final bool Function(String projectId)? suppressExternal;
  final Set<String> _delivering = {};
  final StreamController<String> _changes = StreamController.broadcast();
  Timer? _retry;
  bool _disposed = false;

  Stream<String> get changes => _changes.stream;

  String get _dir => '$stateDir/completion_events';
  String _path(String id) => '$_dir/$id.json';

  Map<String, Object?>? read(String eventId) {
    // A continuation event carries the completion event's evidence.
    if (eventId.endsWith('-continuation')) {
      eventId = eventId.substring(0, eventId.length - '-continuation'.length);
    }
    if (!_eventId.hasMatch(eventId)) return null;
    final r = readStateJson(_path(eventId));
    if (r.missing) return null;
    // A damaged event is not "never published": enqueueing again would publish it twice.
    return r.fault != null ? faultMarker(r.fault!) : r.map;
  }

  void _write(Map<String, Object?> ev) {
    if (_disposed) return;
    Directory(_dir).createSync(recursive: true);
    final id = ev['event_id'] as String;
    guardWrite(_path(id));
    writeAtomic(_path(id), const JsonEncoder.withIndent(' ').convert(ev));
    if (!_changes.isClosed) _changes.add(id);
  }

  /// A read-modify-write of one event under a short cross-process lock (the long delivery lock is a different file
  /// and is never held for this). [change] is synchronous; null writes nothing. Returns the record as it was.
  Map<String, Object?>? _rmw(String id, Map<String, Object?>? Function(Map<String, Object?> current) change) =>
      StateLock.run('$_dir/$id.rmw.lock', () {
        final cur = read(id);
        if (cur == null || faultOf(cur) != null) return cur;
        final next = change(cur);
        if (next != null) _write(next);
        return cur;
      });

  List<Map<String, Object?>> all() {
    final d = Directory(_dir);
    if (!d.existsSync()) return [];
    return [
      for (final f in d.listSync().whereType<File>())
        if (f.path.endsWith('.json') && !f.path.endsWith('.tmp'))
          ?read(f.uri.pathSegments.last.replaceFirst('.json', '')),
    ]..sort((a, b) => '${a['created_at']}'.compareTo('${b['created_at']}'));
  }

  /// Creates the event for a finished execution (once) and delivers it.
  Future<Map<String, Object?>?> enqueue(Execution e) async {
    if (isActive(e.state) || _disposed) return null;
    final id = eventIdFor(e.id);
    final existing = read(id);
    if (existing != null) return existing;
    final local =
        github == null ||
        suppressExternal?.call(e.projectId) == true ||
        github!.settings.excludeProjects.contains(e.projectId);
    final ev = <String, Object?>{
      'event_id': id,
      'execution_id': e.id,
      'project_id': e.projectId,
      'state': 'pending',
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'attempts': 0,
      'channel': local ? 'none' : 'github:${github!.settings.mode}',
    };
    if (local) {
      // No external channel: the event exists for idempotent fetching and
      // acknowledgement; notification and dashboard announce it locally.
      ev
        ..['state'] = 'published'
        ..['published'] = {
          'channel': 'local (notification and dashboard)',
          'at': ev['created_at'],
        };
    }
    _write(ev);
    log('Completion event $id queued.');
    await deliver(id);
    return read(id);
  }

  /// Records the Claude channel's delivery state on the event
  /// (`supervisor_channel`), like the other channels' state.
  void recordSupervisorDelivery(String id, Map<String, Object?> state) {
    _rmw(id, (cur) => {...cur, 'supervisor_channel': state});
  }

  /// Delivers one pending event; on a transient failure schedules a retry
  /// with backoff, on a permanent one (or after the last attempt) marks it
  /// failed. Never delivers the same event twice concurrently.
  Future<void> deliver(String id) async {
    final gh = github;
    final ev = read(id);
    if (gh == null || ev == null || ev['state'] != 'pending' || _disposed) {
      return;
    }
    if (!_delivering.add(id)) return;
    // Cross-process lock (bridge and CLI retry): one delivery at a time per
    // event. An OS lock: a crashed holder releases it with its process.
    final lock = StateLock.tryAcquire('$_dir/$id.lock');
    if (lock == null) {
      _delivering.remove(id);
      return;
    }
    try {
      if (read(id)?['state'] != 'pending') return; // Delivered meanwhile.
      final e = lookup('${ev['execution_id']}');
      if (e == null) return;
      final payload = await payloadOf(e, id);
      final attempts = ((ev['attempts'] as int?) ?? 0) + 1;
      try {
        final result = await gh.publish(
          id,
          payload,
          _title(payload),
          _body(payload),
          cancelled: () => _disposed,
        );
        _rmw(id, (cur) => {
          ...cur,
          'state': cur['state'] == 'acknowledged'
              ? 'acknowledged'
              : 'published',
          'attempts': attempts,
          'published': {
            ...result,
            'mode': gh.settings.mode,
            'repo': gh.settings.repo,
            'at': DateTime.now().toUtc().toIso8601String(),
          },
          'last_error': null,
          'next_attempt_at': null,
        });
        log('Completion event $id published (${gh.settings.mode}).');
      } on GithubError catch (err) {
        // Transient failures (network, rate limits, GitHub outages) are
        // retried without a limit at the backoff's last interval; only a
        // failure a retry cannot fix (auth, missing repo) needs the user.
        final giveUp = !err.transient;
        final wait = backoff[(attempts - 1).clamp(0, backoff.length - 1)];
        _rmw(id, (cur) => {
          ...cur,
          'state': giveUp ? 'failed' : 'pending',
          'attempts': attempts,
          'last_error': err.message,
          'next_attempt_at': giveUp
              ? null
              : DateTime.now().toUtc().add(wait).toIso8601String(),
        });
        log(
          'Completion event $id delivery failed (attempt $attempts): '
          '${err.message}${giveUp ? ' — a retry cannot fix this; fix the cause, then retry it.' : ' — will retry.'}',
        );
        if (!giveUp) _scheduleRetry();
      }
    } finally {
      _delivering.remove(id);
      lock.release();
    }
  }

  /// One timer for the earliest due retry (failed deliveries only; new
  /// completions are delivered as they happen, never polled).
  void _scheduleRetry() {
    if (_disposed) return;
    _retry?.cancel();
    DateTime? next;
    for (final ev in all()) {
      if (ev['state'] != 'pending') continue;
      final at =
          DateTime.tryParse('${ev['next_attempt_at']}') ??
          DateTime.now().toUtc();
      if (next == null || at.isBefore(next)) next = at;
    }
    if (next == null) return;
    var wait = next.difference(DateTime.now().toUtc());
    if (wait.isNegative) wait = Duration.zero;
    _retry = Timer(wait, () async {
      final now = DateTime.now().toUtc();
      for (final ev in all()) {
        final at = DateTime.tryParse('${ev['next_attempt_at']}');
        if (ev['state'] == 'pending' && (at == null || !at.isAfter(now))) {
          await deliver('${ev['event_id']}');
        }
      }
      _scheduleRetry();
    });
  }

  /// Startup: pending events (from before a restart) are delivered again;
  /// the remote idempotency checks make that safe.
  Future<void> start() async {
    for (final ev in all()) {
      if (ev['state'] == 'pending') {
        await deliver('${ev['event_id']}');
      }
    }
    _scheduleRetry();
  }

  /// Records that ChatGPT fetched the event. Returns the record as it was
  /// before (so the caller can tell a duplicate notification).
  Future<Map<String, Object?>?> acknowledge(String id, String by) async {
    final now = DateTime.now().toUtc().toIso8601String();
    final ev = _rmw(id, (ev) => {
      ...ev,
      'state': ev['state'] == 'failed' ? 'failed' : 'acknowledged',
      'acknowledged_at': ev['acknowledged_at'] ?? now,
      'last_fetch_at': now,
      'fetch_count': ((ev['fetch_count'] as int?) ?? 0) + 1,
      'acknowledged_by': by,
    });
    if (ev == null) return null;
    final pr = (ev['published'] as Map?)?['pr_number'];
    if (ev['acknowledged_at'] == null &&
        github != null &&
        github!.settings.closeAfterAck &&
        github!.settings.mode == 'pr_opened' &&
        pr is int) {
      unawaited(github!.closePr(pr).catchError((Object _) {}));
    }
    return ev;
  }

  /// Manual retry of a failed event (CLI).
  Future<Map<String, Object?>?> retry(String id) async {
    final ev = read(id);
    if (ev == null || ev['state'] != 'failed') return ev;
    _rmw(id, (cur) => cur['state'] == 'failed' ? {...cur, 'state': 'pending', 'attempts': 0, 'next_attempt_at': null} : null);
    await deliver(id);
    return read(id);
  }

  /// A synthetic event for checking which GitHub activity triggers a
  /// ChatGPT task; it carries the latest finished execution's facts.
  Future<Map<String, Object?>?> testEvent(Execution e) async {
    final id = 'evt-test-${DateTime.now().toUtc().millisecondsSinceEpoch}';
    _write({
      'event_id': id,
      'execution_id': e.id,
      'project_id': e.projectId,
      'state': 'pending',
      'test': true,
      'created_at': DateTime.now().toUtc().toIso8601String(),
      'attempts': 0,
      'channel': github == null ? 'none' : 'github:${github!.settings.mode}',
    });
    await deliver(id);
    return read(id);
  }

  void dispose() {
    _disposed = true;
    _retry?.cancel();
    _changes.close();
  }

  static String _title(Map<String, Object?> p) =>
      '[bridge] ${p['project_id']} ${p['execution_id']} ${p['outcome']}'
      '${p['test'] == true ? ' (test)' : ''}';

  static String bodyFor(Map<String, Object?> p) => _body(p);

  static String _body(Map<String, Object?> p) {
    final ev = (p['evidence'] as Map?) ?? const {};
    final agentName = agentDisplayName(p['agent'] as String?);
    return [
      '$agentName finished an execution. Event id: `${p['event_id']}`.',
      '',
      '- Project: `${p['project_id']}`',
      '- Execution: `${p['execution_id']}` — ${p['outcome']} (exit ${p['exit_code'] ?? '-'})',
      '- Finished: ${p['finished_at']}',
      '- Evidence finalized: ${ev['finalized']}',
      '- Changed files: ${ev['changed_files']}',
      '- Tests/checks: ${ev['checks_passed']} passed, ${ev['checks_failed']} failed, ${ev['checks_unknown']} unknown',
      '- Unresolved errors: ${ev['unresolved_errors']} (new ${ev['unresolved_new']}); permission denials: ${ev['permission_denials']}',
      '- STATUS.md updated: ${ev['status_md_changed']}',
      '- Needs the user: ${p['needs_user']}',
      '- Automation: ${p['automation_state']}',
      '',
      'Details are only available through the bridge: call '
          '`get_completion_event` with event_id `${p['event_id']}`.',
    ].join('\n');
  }
}

/// The second `execution.completed` delivery of an execution, sent once its
/// review is recorded so the event-triggered task continues the cycle.
String continuationEventIdFor(String executionId, {int revision = 0}) =>
    '${eventIdFor(executionId)}-continuation${revision == 0 ? '' : '-r$revision'}';
