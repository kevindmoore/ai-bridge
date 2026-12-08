import 'dart:async';

import 'package:signals_flutter/signals_flutter.dart';

import '../data/bridge_api.dart';
import '../data/events.dart';
import '../data/models.dart';
import '../data/project_selection.dart' as storage;
import 'connection_warning.dart';
import 'diagnostics.dart';

class MonitorController {
  MonitorController(
    this.api,
    this.events, {
    this.readProject,
    this.saveProject,
    Duration? mutationGuard,
    this.pollSchedule = const [
      Duration(seconds: 5),
      Duration(seconds: 10),
      Duration(seconds: 30),
    ],
    DateTime Function()? clock,
    this.heartbeatGrace = 3,
    this.consistencyAttempts = 5,
    this.consistencyRetryDelay = const Duration(milliseconds: 150),
    this.reconcileDelay = const Duration(seconds: 5),
  }) : clock = clock ?? DateTime.now,
       mutationGuard =
           mutationGuard ?? api.mutationGuard + const Duration(seconds: 2) {
    api.onSignInRequired ??= requireSignIn;
  }
  final Duration mutationGuard;

  /// How many missed server heartbeats make a quiet stream suspect. The server sends one every 15 s; a stream that
  /// raised no error and no event for this many intervals is treated as half-open and re-established. This bounds
  /// one connection attempt only: the controller reconnects and keeps polling until the Bridge answers.
  final int heartbeatGrace;

  /// Bounded read-consistency policy (an explicitly requested UI READ policy, not a Bridge workflow limit; no
  /// workflow, approval or durable operation is ever abandoned by it). A group of reads whose server revisions differ
  /// is read again up to [consistencyAttempts] times, [consistencyRetryDelay] apart. If the server is still changing
  /// on the last attempt, the newest group is shown as an explicitly marked best-effort snapshot ([bestEffortRead])
  /// and one reconciliation read is scheduled [reconcileDelay] later. This keeps the page responsive and showing
  /// current data while the server churns, instead of waiting for a quiet moment that may never come.
  final int consistencyAttempts;
  final Duration consistencyRetryDelay;
  final Duration reconcileDelay;

  /// True while the displayed per-project reads (automation, approvals, review) could not be proven to describe one
  /// server revision. The UI may mark them as possibly mixed; cleared by the next coherent group of reads.
  final bestEffortRead = signal(false);

  /// Fallback polling delays used only while the live connection is down; the last interval repeats.
  final List<Duration> pollSchedule;
  final DateTime Function() clock;
  final String? Function()? readProject;
  final void Function(String)? saveProject;
  final inspectedExecutions = <String, String>{};
  final BridgeApi api;
  final BridgeEvents events;
  final overview = signal<Overview?>(null), selected = signal<String?>(null);
  final automation = signal<Automation?>(null), review = signal<Review?>(null);
  final progress = signal<Json>({}),
      resultSummary = signal<Json>({}),
      scope = signal<OwnerScope?>(null);
  final decisions = signal<List<OwnerDecision>>([]),
      closedDecisions = signal<List<OwnerDecision>>([]),

      /// Open owner decisions in every project (the Approvals list); [decisions] is the selected project's.
      allDecisions = signal<List<OwnerDecision>>([]),

      /// Notification ids dismissed by the owner, kept reactive across responsive layout slots.
      dismissedNotices = signal<Set<String>>(storage.dismissedNotices()),
      connected = signal(false),
      busy = signal(false);
  final notice = signal('');

  /// When project state was last read successfully from the Bridge (stream snapshot or GET).
  final lastRefresh = signal<DateTime?>(null);

  /// True only while the live event stream is open; false means state is refreshed by polling or not at all.
  final live = signal(false);
  Timer? _poll;
  // True from the moment a poll timer fires until its refresh finishes. Together with [_poll] this makes polling
  // single-owner: exactly one of {pending timer, in-flight poll} exists at a time, and only the in-flight poll
  // schedules the next timer when it ends.
  bool _pollInFlight = false;

  /// An owner action's request is with the Bridge: reads would only compete
  /// with it on the server, and the action re-reads everything when it is
  /// answered. Refreshes asked for meanwhile wait for that.
  Completer<void>? _postInFlight;
  int _pollStep = 0;
  Timer? _retryTimer, _reconcileTimer;

  // A failed re-read of the selected project is retried on [pollSchedule] even while the live stream is open
  // (2026-11-26): an open stream with nothing new to send would otherwise leave the page silently stale.
  Timer? _refreshRetry;
  int _refreshRetryStep = 0;
  Completer<void>? _retryWait;
  Future<void>? _foregroundRun;
  // True once a return-to-foreground re-read finished and nothing observable has changed since: the page was not left
  // again and the live connection did not fail. Further foreground signals of that same transition (the browser's
  // visibility/online event, Flutter's `resumed`, showing the Overview) then add nothing.
  bool _foregroundSettled = false;
  // Counts genuine leaves. A return signalled while an earlier run (started before the latest leave) is still in flight
  // cannot share it: that run may have read state from before the change the owner just made, so one follow-up run
  // is chained after it.
  int _leaveEpoch = 0, _runEpoch = 0;
  Future<void>? _foregroundFollow;
  // Counts owner actions the Bridge answered. Reads that started before one finished cannot show its effect, and some
  // (the owner-controls read) carry no revision stamp to prove it, so a group of reads that straddles an action is
  // discarded and read again.
  int _writeEpoch = 0;
  // True while what the page shows is not proven to include everything the owner did or the Bridge changed: an action
  // finished and no read started after it has been applied, a read failed, or a group was discarded or only best-effort.
  bool _unproven = false;
  // Completed by the first applied group of reads that STARTED after the latest owner action (or when the read loop
  // ends). An owner action waits for this, not for the read loop to go quiet: while the Bridge keeps changing the loop
  // keeps following it, and the action must not stay "recording" for as long as that lasts.
  Completer<void>? _readAfterWrite;
  Timer? _watchdog;
  StreamSubscription<void>? _networkSub;

  /// The newest server stamp seen on an overview. A response built earlier by the same server process is stale
  /// and never replaces it; a different boot id is a restarted server and is accepted as new.
  DateTime? _stampAt;
  String? _bootId;
  int? _revision;

  /// Whether a response built by [boot] at [at] / [revision] is older than the state this page already holds: the
  /// same server process at a lower revision (or earlier time), or a previous process after a newer one was seen.
  /// By default "the state this page holds" is the newest stamp seen so far. A group of reads passes the stamp that was
  /// current when it STARTED: such a read must be at least that new, but it is not stale merely because the live stream
  /// delivered something newer while a slow read was still in flight (that only means a follow-up read is due).
  bool _isOlder(String? boot, DateTime? at, int? revision, {({String? boot, DateTime? at, int? revision})? mark}) {
    final markBoot = mark == null ? _bootId : mark.boot,
        markAt = mark == null ? _stampAt : mark.at,
        markRevision = mark == null ? _revision : mark.revision;
    if (boot == null || markBoot == null) return false;
    if (boot == markBoot) {
      if (revision != null && markRevision != null) return revision < markRevision;
      return at != null && markAt != null && at.isBefore(markAt);
    }
    return at != null && markAt != null && at.isBefore(markAt);
  }

  void _noteStamp(String? boot, DateTime? at, int? revision) {
    if (boot == null && at == null) return;
    // Decide "new server process" BEFORE recording the boot id; comparing afterwards can never be true.
    final restarted = boot != null && boot != _bootId;
    if (restarted) _revision = null;
    _bootId = boot ?? _bootId;
    if (at != null && (_stampAt == null || at.isAfter(_stampAt!) || restarted)) _stampAt = at;
    if (revision != null && (_revision == null || revision > _revision!)) _revision = revision;
  }

  /// Last time anything proved the stream alive (overview, heartbeat or completion), for the "last confirmed" line.
  final lastConfirmed = signal<DateTime?>(null);

  /// Non-empty while a mutation's outcome is unknown. No further mutation is sent until durable state is re-read.
  final unreconciled = signal('');

  /// The session ended. Nothing navigates away, so unsent drafts survive until the owner chooses to sign in.
  final signInRequired = signal(false);
  EventConnection? _bridge, _execution;
  StreamSubscription<BridgeEvent>? _bridgeSub, _executionSub;
  String? _streamId;
  String _resultKey = '';
  String? _transportNotice;
  String? _readNotice;
  String? _lastRefreshError;

  /// Whether the background connection has been failing for 10 continuous seconds while visible.
  /// Background failures only feed this; failures of something the owner just did set [notice]
  /// at once, as before.
  late final connectionWarning = ConnectionWarning(now: clock);

  /// Why the last read of the saved state failed, or empty. Shown with a retry; never read as "nothing is saved".
  final readFailure = signal('');
  Completer<void>? _refreshCompletion;
  int _overviewGeneration = 0;
  int _streamRevision = 0;

  /// How many times a group of reads straddled a state change (or a restart) and was read again; for diagnostics.
  int _incoherentReads = 0;
  int get incoherentReads => _incoherentReads;
  int _resultRevision = 0;
  int _resultSummaryRevision = 0;
  int _selection = 0;
  bool _again = false, _closed = false;
  Project? get project =>
      overview.value?.projects.where((p) => p.id == selected.value).firstOrNull;
  bool get canApprove => overview.value?.canApprove == true;
  bool get canDecide => overview.value?.canDecide == true;
  bool get local => overview.value != null && !overview.value!.readOnly;
  void _set<T>(Signal<T> s, T v, dynamic Function(T) json) {
    if (identity(json(s.peek())) != identity(json(v))) s.value = v;
  }

  void _openBridgeStream() {
    _bridgeSub?.cancel();
    _bridge?.close();
    _bridge = events.open('bridge-events');
    _bridgeSub = _bridge!.events.listen((event) {
      if (_closed) return;
      if (event.type != 'error' && event.type != 'invalid' && event.type != 'session_expired') {
        lastConfirmed.value = clock();
      }
      if (event.type == 'heartbeat') {
        final boot = event.data['boot_id'] as String?;
        final restarted = _bootId != null && boot != null && boot != _bootId;
        final beatRevision = (event.data['revision'] as num?)?.toInt();
        // The server's state moved on without an overview reaching us (a dropped or deduplicated event): read again.
        final behind = !restarted && beatRevision != null && _revision != null && beatRevision > _revision!;
        final seconds = (event.data['interval_seconds'] as num?)?.toInt() ?? 15;
        _armWatchdog(Duration(seconds: seconds * heartbeatGrace));
        live.value = true;
        connectionWarning.recovered(); // the Bridge itself just spoke
        // A new boot id means the Bridge restarted while this page held state: re-read instead of trusting it.
        if (restarted || behind) unawaited(refreshAll());
        return;
      }
      if (event.type == 'open') {
        // The stream is back: stop polling and re-read everything, since events were missed while it was down.
        live.value = true;
        _stopPolling();
        unawaited(refreshAll());
      }
      // A transport handshake alone does not establish fresh project state.
      if (event.type == 'error' ||
          event.type == 'invalid' ||
          event.type == 'session_expired') {
        connected.value = false;
        live.value = false;
        _foregroundSettled = false;
        _watchdog?.cancel();
        connectionWarning.failed(connectionWarning.begin());
        _startPolling();
      }
      if (event.type == 'session_expired') {
        notice.value =
            'Your remote session expired. Sign in again before approving.';
      }
      if (event.type == 'overview') {
        live.value = true;
        if (acceptOverview(event.data)) connectionWarning.recovered();
      }
      if (event.type == 'completion') unawaited(refresh());
    });
  }

  void _armWatchdog(Duration silence) {
    _watchdog?.cancel();
    _watchdog = Timer(silence, () {
      if (_closed) return;
      // No event and no error for several heartbeat intervals: the connection is half-open. Say so, reconnect,
      // and keep polling until the new stream answers.
      connected.value = false;
      live.value = false;
      _foregroundSettled = false;
      connectionWarning.failed(connectionWarning.begin());
      _openBridgeStream();
      _startPolling();
    });
  }

  void _startPolling() {
    if (_closed || _poll != null || _pollInFlight) return;
    _scheduleNextPoll();
  }

  void _scheduleNextPoll() {
    if (_closed || _poll != null || _pollInFlight) return;
    final delay = pollSchedule[_pollStep.clamp(0, pollSchedule.length - 1)];
    _poll = Timer(delay, () async {
      _poll = null;
      if (_closed || live.peek()) return;
      _pollStep++;
      _pollInFlight = true;
      try {
        // EventSource does not reconnect once the browser has closed it; open a new one on every attempt.
        _openBridgeStream();
        await refreshAll();
      } finally {
        _pollInFlight = false;
      }
      // A stream error raised during the refresh was ignored by _startPolling (we were in flight); this is the
      // only place that continues the chain.
      if (!_closed && !live.peek()) _scheduleNextPoll();
    });
  }

  void _stopPolling() {
    _poll?.cancel();
    _poll = null;
    _pollStep = 0;
  }

  /// The page became visible again (tab resumed, network back, Overview shown): re-read durable state
  /// instead of trusting what was held while suspended, and make sure the live stream is open.
  ///
  /// [pageVisible] is true for an actual resume (Flutter `resumed`, showing the Overview). A network-reconnect
  /// signal is not one: it re-reads like a resume but says nothing about whether the page is visible, so it
  /// passes false and never turns the connection warning back on for a hidden tab.
  Future<void> returnedToForeground({bool pageVisible = true}) {
    if (_closed) return Future.value();
    if (pageVisible) connectionWarning.show(); // nothing from before is carried over; the re-read starts a fresh count
    if (_foregroundSettled) return Future.value();
    // One transition is reported by several signals at once (browser network/visibility, Flutter `resumed`,
    // showing the Overview). While its reopen + read is in flight, later signals share it instead of reopening the
    // stream and re-reading again. Once it finishes, a new signal is a genuine later transition and runs again.
    // (Coalescing is by in-flight state, not by a time window, so no real transition is ever suppressed.)
    final running = _foregroundRun;
    if (running != null) {
      if (_leaveEpoch == _runEpoch) return running;
      return _foregroundFollow ??= running.then((_) {
        _foregroundFollow = null;
        return returnedToForeground();
      });
    }
    _runEpoch = _leaveEpoch;
    final run = _returnedToForeground(_leaveEpoch).whenComplete(() => _foregroundRun = null);
    _foregroundRun = run;
    return run;
  }

  /// The page was left (tab hidden or app paused, or another page was shown over the Overview). The next
  /// [returnedToForeground] is a genuine new transition and re-reads and reopens again.
  void leftForeground() {
    connectionWarning.hide();
    _leaveEpoch++;
    _foregroundSettled = false;
  }

  /// An owner page (approval, decision, details) was closed and the screen under it is showing again. If what is
  /// shown is not proven to include everything the owner did there (an action finished and no read that began after it
  /// has been applied, or the last reads failed or were only best-effort), read it again now; the read joins any read
  /// in flight. When everything is proven there is nothing to read: the stream is healthy and its events keep the screen
  /// current, so closing a page never reopens the stream or re-reads state by itself.
  void returnedToRoute() {
    if (_closed || !_unproven) return;
    unawaited(refresh());
  }

  Future<void> _returnedToForeground(int epoch) async {
    // A stream that went half-open while suspended raised no error, so `live` cannot be trusted after a suspend:
    // re-establish it (the old one is closed first, so streams never duplicate).
    _foregroundSettled = false;
    _openBridgeStream();
    await refreshAll();
    // Settled only if the re-read reached the Bridge and the stream did not fail meanwhile (a failure clears it).
    if (!_closed && connected.peek() && epoch == _leaveEpoch) _foregroundSettled = true;
  }

  Future<void> start() async {
    _networkSub ??= events.networkBack.listen((_) => unawaited(returnedToForeground(pageVisible: false)));
    _openBridgeStream();
    final epoch = _overviewGeneration;
    final attempt = connectionWarning.begin();
    try {
      final data = await api.get('overview');
      if (!_closed && epoch == _overviewGeneration && acceptOverview(data)) {
        connectionWarning.recovered(attempt);
      }
    } catch (e) {
      if (!_closed && epoch == _overviewGeneration) {
        // A background read: held back until it has failed for 10 continuous seconds.
        _transportNotice = '$e';
        connectionWarning.failed(attempt);
      }
    }
  }

  bool acceptOverview(Json data) {
    if (_closed) return false;
    final at = DateTime.tryParse('${data['generated_at'] ?? ''}');
    final boot = data['boot_id'] as String?;
    final revision = (data['revision'] as num?)?.toInt();
    // Out of order: this page already shows state built later (same server process, higher revision or time), or
    // by a newer server process. An older answer, including one from a previous boot, never replaces it.
    if (_isOlder(boot, at, revision)) return false;
    // The server's state moved on (higher revision, or a restarted process) since the last overview this page took.
    // What the per-project reads show (continuation, decisions, review) can change without any overview-visible
    // change, so those reads follow the revision, not only the overview's own content.
    final advanced = (revision != null && _revision != null && revision > _revision!) ||
        (boot != null && _bootId != null && boot != _bootId);
    _noteStamp(boot, at, revision);
    _overviewGeneration++;
    if (notice.peek() == _transportNotice) notice.value = '';
    _transportNotice = null;
    final old = overview.peek();
    final value = Overview(data);
    final relevant = {
      for (final k in [
        'projects',
        'awaiting_review',
        'read_only',
        'allow_launch',
        'allow_stop',
        'owner_decisions',
        'owner_actions',
        'authentication',
        'capabilities',
        'approval_actions',
      ])
        k: data[k],
    };
    final previous = {for (final k in relevant.keys) k: old?.raw[k]};
    batch(() {
      final next = value.projects
          .where((p) => p.id == selected.peek())
          .firstOrNull
          ?.latestResult;
      final key = identity(
        next == null
            ? null
            : {
                'id': next.id,
                'review': next.review,
                'accepted': next.raw['acceptance_met'],
              },
      );
      if (key != _resultKey) {
        _resultKey = key;
        _resultRevision++;
        review.value = null;
        resultSummary.value = {};
      }
      if (identity(relevant) != identity(previous)) overview.value = value;
    });
    connected.value = true;
    lastRefresh.value = clock();
    if (!value.projects.any((p) => p.id == selected.peek())) {
      final saved = readProject?.call();
      final fallback =
          value.projects.where((p) => p.id == saved).firstOrNull ??
          value.projects.where((p) => p.active != null).firstOrNull ??
          value.projects
              .where((p) => p.autonomous && p.automation == 'enabled')
              .firstOrNull ??
          value.projects.firstOrNull;
      selectProject(fallback?.id);
    } else {
      _connectExecution();
      if (advanced || identity(relevant) != identity(previous)) unawaited(refresh());
    }
    return true;
  }

  void selectProject(String? id) {
    if (_closed || id == selected.peek()) return;
    final projects = overview.peek()?.projects ?? <Project>[];
    if (id == null ? projects.isNotEmpty : !projects.any((p) => p.id == id)) {
      return;
    }
    if (id != null) saveProject?.call(id);
    _selection++;
    batch(() {
      selected.value = id;
      automation.value = null;
      review.value = null;
      scope.value = null;
      decisions.value = [];
      closedDecisions.value = [];
      progress.value = {};
      resultSummary.value = {};
      notice.value = '';
    });
    final next = project?.latestResult;
    _resultKey = identity(
      next == null
          ? null
          : {
              'id': next.id,
              'review': next.review,
              'accepted': next.raw['acceptance_met'],
            },
    );
    _resultRevision++;
    _connectExecution();
    unawaited(refresh());
  }

  void _connectExecution() {
    final p = project;
    final id = p?.active?.id ?? p?.latestResult?.id;
    if (id == _streamId) return;
    _executionSub?.cancel();
    _execution?.close();
    _streamId = id;
    progress.value = {};
    final streamRevision = ++_streamRevision;
    if (id == null) return;
    _execution = events.open('executions/${Uri.encodeComponent(id)}/stream');
    _executionSub = _execution!.events.listen((event) {
      if (_closed || _streamId != id || streamRevision != _streamRevision) {
        return;
      }
      if (event.type == 'error' || event.type == 'reset') {
        // The progress stream ended (the browser closes it permanently on some failures). Forget it so the next
        // overview or poll opens a fresh one, and re-read the result from durable state meanwhile.
        _executionSub?.cancel();
        _execution?.close();
        _streamId = null;
        unawaited(refresh());
        return;
      }
      if (event.type == 'summary' &&
          object(event.data['execution'])['id'] == id) {
        if (project?.latestResult?.id == id) {
          _resultSummaryRevision++;
          _set(resultSummary, event.data, (v) => v);
        }
        final clean = sanitizeProgress(event.data);
        if (clean.problems.isNotEmpty) {
          DisplayDiagnostics.instance.report(
            'data',
            'Streamed progress had an unexpected shape and was shown in a safe form.',
            error: FormatException(clean.problems.join('; ')),
          );
        }
        _set(
          progress,
          clean.value,
          (v) => {
            for (final k in [
              'execution',
              'activity',
              'subagents',
              'progress',
              'metrics',
              'engineering',
              'delivery',
            ])
              k: v[k],
          },
        );
      }
    });
  }

  Future<void> refreshAll() async {
    final epoch = _overviewGeneration;
    final attempt = connectionWarning.begin();
    try {
      final data = await api.get('overview');
      if (!_closed && epoch == _overviewGeneration && acceptOverview(data)) {
        connectionWarning.recovered(attempt);
      }
    } catch (e) {
      if (!_closed && epoch == _overviewGeneration) {
        // Actions stay disabled at once, but the owner is only warned after 10 continuous seconds.
        connected.value = false;
        _transportNotice =
            'The Bridge could not be reached. Showing the last recorded state.';
        connectionWarning.failed(attempt);
      }
    }
    await refresh();
  }

  Future<void> refresh() {
    if (_closed || selected.peek() == null) return Future.value();
    if (_postInFlight != null) return _postInFlight!.future;
    if (_refreshCompletion != null) {
      _again = true;
      return _refreshCompletion!.future;
    }
    final completion = Completer<void>();
    _refreshCompletion = completion;
    unawaited(_refreshLoop(completion));
    return completion.future;
  }

  Future<void> _refreshLoop(Completer<void> completion) async {
    var attempts = 0;
    try {
      do {
        _again = false;
        final pid = selected.peek()!, generation = _selection;
        // What this page already held when the group started: every read must be at least that new.
        final mark = (boot: _bootId, at: _stampAt, revision: _revision), startWrites = _writeEpoch;
        final resultId = project?.latestResult?.id,
            resultRevision = _resultRevision,
            summaryRevision = _resultSummaryRevision;
        try {
          final stamps = <Stamp>[];
          final results = await Future.wait([
            api.get('projects/${Uri.encodeComponent(pid)}/automation', onStamp: stamps.add),
            api.get('approvals', onStamp: stamps.add),
            if (resultId != null)
              api.get('executions/${Uri.encodeComponent(resultId)}/review', onStamp: stamps.add),
            if (resultId != null)
              api
                  .get('executions/${Uri.encodeComponent(resultId)}', onStamp: stamps.add)
                  .catchError(
                    (Object e) => <String, dynamic>{'read_error': '$e'},
                  ),
          ]);
          if (_closed || generation != _selection || pid != selected.peek()) {
            continue;
          }
          // One coherent snapshot: the reads must describe the same state. Reads of different server processes, or
          // of different state revisions (a change happened between them), are not applied together: read again.
          // An answer older than what this page already shows is discarded the same way.
          // An owner action finished while these reads were in flight: they may predate it, and the owner-controls
          // read cannot prove otherwise. Not applied; read again (the epoch only moves on an owner action).
          if (startWrites != _writeEpoch) {
            _unproven = true;
            _again = true;
            continue;
          }
          final stamped = stamps.where((x) => x.boot != null).toList();
          final boots = stamped.map((x) => x.boot).toSet();
          final revisions = stamped.map((x) => x.revision).toSet();
          // Stale means older than what the page held when the group started (a cached, replayed or out-of-order
          // answer). A stream event that overtook a slow group is not staleness: that group is newer than anything
          // shown, and the overview change that overtook it has already queued the follow-up read.
          final stale = stamped.any((x) => _isOlder(x.boot, x.at, x.revision, mark: mark));
          final incoherent = stale || boots.length > 1 || (revisions.length > 1 && !revisions.contains(null));
          var bestEffort = false;
          if (incoherent) {
            _incoherentReads++;
            _unproven = true;
            if (++attempts < consistencyAttempts) {
              await _pause(consistencyRetryDelay);
              if (_closed) break;
              _again = true;
              continue;
            }
            // Budget spent while the server kept changing. Never present this as consistent: an answer older than
            // what is shown is still discarded (the reconciliation read below keeps it from being abandoned); anything
            // else is applied, marked best-effort, and reconciled later.
            _scheduleReconcile();
            if (stale) continue;
            bestEffort = true;
          }
          attempts = 0;
          if (!bestEffort) {
            for (final x in stamped) {
              _noteStamp(x.boot, x.at, x.revision);
            }
            _reconcileTimer?.cancel();
            _reconcileTimer = null;
          }
          bestEffortRead.value = bestEffort;
          _unproven = bestEffort;
          if (_readAfterWrite?.isCompleted == false) _readAfterWrite!.complete();
          _lastRefreshError = null;
          _refreshRecovered();
          readFailure.value = '';
          lastRefresh.value = clock();
          if (notice.peek() == _readNotice) notice.value = '';
          _readNotice = null;
          final a = Automation(results[0]);
          if (a.project != pid) {
            throw BridgeFailure(
              'The Bridge returned another project. Refresh before acting.',
            );
          }
          final owner = results[1];
          final s = objects(owner['owner_controls'])
              .where((x) => x['project'] == pid)
              .firstOrNull;
          batch(() {
            _set(automation, a, (v) => v?.raw);
            _set(scope, s == null ? null : OwnerScope(s), (v) => v?.raw);
            _set(
              decisions,
              objects(owner['needs_decision'])
                  .where((d) => d['project'] == pid)
                  .map(OwnerDecision.new)
                  .toList(),
              (v) => v.map((d) => d.raw).toList(),
            );
            _set(
              allDecisions,
              objects(owner['needs_decision']).map(OwnerDecision.new).toList(),
              (v) => v.map((d) => d.raw).toList(),
            );
            _set(
              closedDecisions,
              (objects(owner['history'])
                  .where((d) => d['project'] == pid)
                  .map(OwnerDecision.new)
                  .toList()
                ..sort(
                  (a, b) =>
                      text(b.recordedOutcome['at'])
                          .compareTo(text(a.recordedOutcome['at'])),
                )),
              (v) => v.map((d) => d.raw).toList(),
            );
            if (resultId != null && resultRevision == _resultRevision) {
              final summary = results[3];
              if (summaryRevision == _resultSummaryRevision &&
                  object(summary['execution'])['id'] == resultId &&
                  (object(summary['execution'])['project_id'] == null ||
                      object(summary['execution'])['project_id'] == pid)) {
                _set(resultSummary, summary, (v) => v);
              }
              final r = Review(results[2]);
              if (r.executionId == resultId &&
                  r.project == pid &&
                  project?.latestResult?.id == resultId) {
                final old = review.peek();
                final oldAt = DateTime.tryParse(text(old?.decision['at']));
                final at = DateTime.tryParse(text(r.decision['at']));
                if (old?.executionId != resultId ||
                    oldAt == null ||
                    at != null && !at.isBefore(oldAt)) {
                  _set(review, r, (v) => v?.raw);
                }
              }
            }
          });
          if (resultId != null &&
              resultRevision == _resultRevision &&
              results[3]['read_error'] != null) {
            _lastRefreshError = text(results[3]['read_error']);
            _readNotice =
                'Completion delivery could not be refreshed: $_lastRefreshError. The Monitor is retrying.';
            notice.value = _readNotice!;
            _scheduleRefreshRetry();
          }
        } catch (e) {
          if (!_closed && generation == _selection) {
            _lastRefreshError = '$e';
            _readNotice = 'The Monitor could not refresh and is retrying: $e';
            notice.value = _readNotice!;
            readFailure.value = '$e';
            _scheduleRefreshRetry();
          }
        }
      } while (_again && !_closed);
    } finally {
      if (identical(_refreshCompletion, completion)) _refreshCompletion = null;
      if (_readAfterWrite?.isCompleted == false) _readAfterWrite!.complete();
      completion.complete();
    }
  }

  /// Re-reads everything after a failed project read, on [pollSchedule] (the last interval repeats), until a read
  /// succeeds. One retry is pending at a time; a successful read from any source cancels it.
  void _scheduleRefreshRetry() {
    if (_closed || _refreshRetry != null) return;
    final delay = pollSchedule[_refreshRetryStep.clamp(0, pollSchedule.length - 1)];
    _refreshRetryStep++;
    _refreshRetry = Timer(delay, () {
      _refreshRetry = null;
      if (!_closed) unawaited(refreshAll());
    });
  }

  void _refreshRecovered() {
    _refreshRetry?.cancel();
    _refreshRetry = null;
    _refreshRetryStep = 0;
  }

  /// A cancellable wait: disposal ends it immediately so no pending work outlives the controller.
  Future<void> _pause(Duration d) {
    final wait = Completer<void>();
    _retryWait = wait;
    _retryTimer = Timer(d, () {
      if (!wait.isCompleted) wait.complete();
    });
    return wait.future;
  }

  void _scheduleReconcile() {
    if (_closed || _reconcileTimer != null) return;
    _reconcileTimer = Timer(reconcileDelay, () {
      _reconcileTimer = null;
      if (!_closed) unawaited(refresh());
    });
  }

  Future<Json> mutate(
    String path,
    Json body,
    String header, {
    bool localOnly = true,
    // Called once the Bridge confirmed the write, before the view is re-read.
    void Function()? onRecorded,
  }) async {
    if (_closed || busy.peek()) {
      throw BridgeFailure(
        'Another owner action is still waiting for its result. Nothing was submitted.',
        submission: Submission.notSubmitted,
      );
    }
    if (unreconciled.peek().isNotEmpty) {
      // A potentially duplicate action is never sent on a view from before the unknown outcome.
      busy.value = true;
      final ok = await reconcile();
      if (!_closed) busy.value = false;
      throw BridgeFailure(
        ok
            ? 'The current saved state was re-read after the earlier uncertain action. Review it, then repeat the action only if it is still needed.'
            : 'The earlier action is still unconfirmed and the Bridge could not be reached to re-read its state. Nothing was sent.',
        submission: Submission.notSubmitted,
        retryable: true,
      );
    }
    if (!connected.peek()) {
      throw BridgeFailure(
        'The Monitor is not connected to the Bridge. Nothing was submitted. Reconnect and refresh before acting.',
        submission: Submission.notSubmitted,
        retryable: true,
      );
    }
    if (localOnly && !local) {
      throw BridgeFailure(
        'This control requires the local owner on the Mac. Nothing was submitted.',
        submission: Submission.notSubmitted,
      );
    }
    final generation = _selection;
    busy.value = true;
    try {
      final Json result;
      final posting = _postInFlight = Completer<void>();
      try {
        result = await api
            .post(path, body, header)
            .timeout(
              mutationGuard,
              onTimeout: () => throw BridgeFailure(
                BridgeApi.uncertainMessage,
                uncertain: true,
              ),
            );
      } on BridgeFailure catch (e) {
        if (e.uncertain) {
          unreconciled.value = path;
          if (!_closed && generation == _selection) notice.value = e.message;
          _endPost(posting);
          unawaited(reconcile());
        }
        rethrow;
      } finally {
        _endPost(posting);
      }
      onRecorded?.call();
      if (!_closed && generation == _selection) {
        notice.value = text(
          result['launch_blocked_because'],
          text(result['launch_state'], 'The Bridge recorded your action.'),
        );
        // The action is recorded: anything read before this point cannot show it.
        _writeEpoch++;
        _unproven = true;
        final written = _readAfterWrite = Completer<void>();
        // Re-read the overview. A stream snapshot that arrives while this GET is in flight does not invalidate it:
        // `acceptOverview` itself refuses whichever answer is older than the state already shown, so the newer of the
        // two wins. (Only an answer with no stamp to order it by is read again, since nothing else could tell.)
        var accepted = false;
        while (!_closed && generation == _selection && !accepted) {
          final epoch = _overviewGeneration;
          try {
            final data = await api.get('overview');
            if (!_closed && generation == _selection) {
              final ordered = data['boot_id'] != null || data['revision'] != null || data['generated_at'] != null;
              if (ordered || epoch == _overviewGeneration) {
                acceptOverview(data);
                accepted = true;
              }
            }
          } catch (e) {
            if (!_closed && generation == _selection) {
              connected.value = false;
              _transportNotice =
                  'The action was recorded; current project state could not be refreshed: $e';
              notice.value = _transportNotice!;
            }
            break;
          }
        }
        if (!_closed && generation == _selection) {
          await Future.any([refresh(), written.future]);
          if (_lastRefreshError != null &&
              !_closed &&
              generation == _selection) {
            _readNotice =
                'The action was recorded; current state could not be refreshed: $_lastRefreshError';
            notice.value = _readNotice!;
          }
        }
      }
      return {
        ...result,
        '_view_refresh_failed':
            _closed || !connected.peek() || _lastRefreshError != null,
      };
    } on BridgeFailure catch (e) {
      if (!_closed && generation == _selection && !e.uncertain) {
        notice.value = e.message;
        // A refused action (stale, already handled) means the view was out of date: re-read it.
        unawaited(refreshAll());
      }
      rethrow;
    } finally {
      if (!_closed) busy.value = false;
    }
  }

  void _endPost(Completer<void> posting) {
    if (identical(_postInFlight, posting)) _postInFlight = null;
    if (!posting.isCompleted) posting.complete();
  }

  /// Re-reads durable state (GET only). Clears [unreconciled] only when the read succeeded.
  Future<bool> reconcile() async {
    if (_closed) return false;
    await refreshAll();
    final ok =
        !_closed &&
        connected.peek() &&
        _lastRefreshError == null &&
        _transportNotice == null;
    if (ok && unreconciled.peek().isNotEmpty) {
      unreconciled.value = '';
      notice.value = 'The earlier action was not confirmed by the Bridge. The current saved state has been re-read and is shown. Check it before repeating the action.';
    }
    return ok;
  }

  void requireSignIn() {
    if (_closed || signInRequired.peek()) return;
    signInRequired.value = true;
    notice.value = 'Your session ended. Nothing was discarded; sign in again to continue. Unsent text on this page is preserved until you leave it.';
  }

  void dismissNotice(String id) {
    storage.dismissNotice(id);
    if (!dismissedNotices.peek().contains(id)) {
      dismissedNotices.value = {...dismissedNotices.peek(), id};
    }
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _stopPolling();
    _retryTimer?.cancel();
    _reconcileTimer?.cancel();
    _refreshRetry?.cancel();
    if (_retryWait?.isCompleted == false) _retryWait!.complete();
    _watchdog?.cancel();
    await _networkSub?.cancel();
    await _bridgeSub?.cancel();
    await _executionSub?.cancel();
    _bridge?.close();
    _execution?.close();
    overview.dispose();
    selected.dispose();
    automation.dispose();
    readFailure.dispose();
    review.dispose();
    progress.dispose();
    resultSummary.dispose();
    scope.dispose();
    decisions.dispose();
    closedDecisions.dispose();
    allDecisions.dispose();
    dismissedNotices.dispose();
    connected.dispose();
    connectionWarning.dispose();
    busy.dispose();
    notice.dispose();
    lastRefresh.dispose();
    lastConfirmed.dispose();
    live.dispose();
    bestEffortRead.dispose();
    unreconciled.dispose();
    signInRequired.dispose();
  }
}
