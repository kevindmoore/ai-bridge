import 'dart:convert';
import 'dart:io';

import 'managed_window.dart';

/// Outcome of one delivery attempt to the ChatGPT conversation.
class DeliveryResult {
  DeliveryResult({
    required this.submitted,
    this.confirmed = false,
    this.responseFinished = false,
    this.retryable = false,
    this.localUnavailable = false,
    this.error,
    this.checks = const [],
    this.restore,
    this.ownTextLeft,
    this.alreadyPosted = false,
    this.superseded,
    this.method,
  });

  /// Digest of the Bridge's own text a failed attempt left in the composer
  /// (recorded, so it is recognized as the Bridge's next time).
  final String? ownTextLeft;

  /// The composer held this very message, but its marker was already in
  /// the conversation: nothing was sent (it may have been posted).
  final bool alreadyPosted;

  /// Digest of the Bridge's own earlier message that this one replaced.
  final String? superseded;

  /// How the message was entered (or `resumed`).
  final String? method;

  /// Whether the user's front app, front Chrome window and its selected tab
  /// were put back after the handoff (`restored`, details).
  final Map<String, Object?>? restore;

  /// The local path cannot be used for now (Chrome is not running):
  /// like a locked session, the handoff waits without counting an attempt.
  final bool localUnavailable;

  /// The Send control was pressed (the message may be in the conversation).
  final bool submitted;

  /// The message's marker appeared in the conversation.
  final bool confirmed;
  final bool responseFinished;

  /// Nothing was submitted and trying later may succeed (composer busy,
  /// generating, browser or tab not available).
  final bool retryable;
  final String? error;
  final List<Map<String, Object?>> checks;
}

/// Delivers a message to the user's ChatGPT conversation.
abstract class ChatChannel {
  /// Delivers [message] (containing [marker]) unless the handoff switch or
  /// [projectId]'s automation turns off before Send is pressed.
  Future<DeliveryResult> deliver(
    String message,
    String marker,
    String projectId,
  );
}

/// A channel that can tell when delivery is impossible for now because of
/// the Mac's session (screen locked or shielded, displays asleep, screen
/// saver), before anything is touched.
abstract class SessionAware {
  /// Why delivery must wait, or null when the session is available.
  Future<String?> unavailable();

  /// Whether a handoff could be delivered locally right now, and why not,
  /// for status displays: `available`, `reason` and `kind` (displays_asleep,
  /// screen_saver, locked, chrome). Never wakes anything.
  Future<Map<String, Object?>> observe();
}

/// The user's own Chrome, through macOS Accessibility (the Swift helper)
/// and Chrome scripting addressed by process id. No ChatGPT endpoints, no
/// page JavaScript, no reading of ChatGPT's replies.
class ChromeChat implements ChatChannel, SessionAware {
  ChromeChat({
    required this.helper,
    required this.conversationUrl,
    this.stateDir,
    this.timeoutSeconds = 180,
    ChromeWindows? windows,
    Future<Map<String, Object?>> Function(List<String> args)? runHelper,
    this.readyTimeout = const Duration(seconds: 20),
    this.poll = const Duration(seconds: 1),
    this.wakeDisplays = false,
    Future<void> Function(List<String> args)? power,
  }) : windows = windows ?? JxaChromeWindows(),
       _runHelper = runHelper,
       _power = power ?? _runPower {
    managed = ManagedWindow(this.windows, stateDir: stateDir);
  }

  /// The Bridge's own Chrome window for the conversation.
  late final ManagedWindow managed;

  /// Re-checked right before Send (set by the handoff agent for each
  /// delivery): why the notification must not go out any more (already
  /// reviewed, a successor exists, the claim moved), or null.
  Future<String?> Function()? beforeSubmit;

  /// Digests of every message the Bridge entered into the conversation
  /// (the agent's own records): the helper treats the composer's text as
  /// the Bridge's only when it is exactly one of them, and may then resume
  /// or replace it. Any other text is a draft that is never touched.
  Set<String> ownDigests = const {};

  Map<String, String> get _ownEnv => {
    'BRIDGE_OWN_DIGESTS': ownDigests.join(','),
    'BRIDGE_RESUME': '1',
  };

  /// Opt-in (`chatgpt_handoff.wake_displays_for_handoff`): when the session
  /// is only shielded because the displays sleep, wake them with a
  /// user-activity assertion, deliver, and put them back to sleep. Never
  /// when macOS asks for a password (then the handoff waits for the user).
  final bool wakeDisplays;
  final Future<void> Function(List<String> args) _power;
  DateTime? _wakeRefusedAt;
  bool _woke = false;

  /// `caffeinate -u` (declare user activity) and `pmset displaysleepnow`.
  static Future<void> _runPower(List<String> args) async {
    await Process.run(args.first, args.sublist(1));
  }

  /// Why the session cannot show Chrome to accessibility right now.
  static String? sessionBlock(Map<String, Object?> env) {
    if (env['screensaver'] == true) return 'the screen saver is running';
    if (env['all_displays_asleep'] == true) return 'the displays are asleep';
    if (env['screen_locked'] == true) return 'the screen is locked';
    return null;
  }

  @override
  Future<Map<String, Object?>> observe() async {
    final env = await helperRun(['env']);
    final why = sessionBlock(env);
    final kind = env['screensaver'] == true
        ? 'screen_saver'
        : env['all_displays_asleep'] == true
        ? 'displays_asleep'
        : env['screen_locked'] == true
        ? 'locked'
        : null;
    if (why != null) return {'available': false, 'reason': why, 'kind': kind};
    if (await chromePid() == null) {
      return {
        'available': false,
        'reason': 'Chrome is not running',
        'kind': 'chrome',
      };
    }
    return {'available': true, 'reason': null, 'kind': null};
  }

  @override
  Future<String?> unavailable() async {
    var env = await helperRun(['env']);
    final why = sessionBlock(env);
    if (why == null) return null;
    final now = DateTime.now();
    final recentlyRefused =
        _wakeRefusedAt != null &&
        now.difference(_wakeRefusedAt!) < const Duration(minutes: 30);
    if (wakeDisplays &&
        env['all_displays_asleep'] == true &&
        env['screensaver'] != true &&
        !recentlyRefused) {
      await _power(['/usr/bin/caffeinate', '-u', '-t', '5']);
      for (var i = 0; i < 8; i++) {
        env = await helperRun(['env']);
        if (sessionBlock(env) == null) {
          _woke = true;
          return null;
        }
        await Future<void>.delayed(poll);
      }
      // Still locked: macOS wants the password. Never entered; wait.
      _wakeRefusedAt = now;
      await _power(['/usr/bin/pmset', 'displaysleepnow']);
      return '$why and macOS requires your password to unlock; the handoff '
          'waits until you are back (nothing is lost)';
    }
    return '$why; the handoff waits until you are back (nothing is lost)';
  }

  /// The bridge state directory: the helper re-reads the handoff switch
  /// and the project's automation state right before typing and sending.
  final String? stateDir;
  final String helper;

  /// The conversation handoffs go to; the agent may change it while
  /// running (each delivery reads it when it starts).
  String conversationUrl;
  final int timeoutSeconds;
  final ChromeWindows windows;

  /// How long a just-selected tab may take to become visible to
  /// accessibility and finish loading (Chrome reloads tabs it unloaded to
  /// save memory).
  final Duration readyTimeout;
  final Duration poll;
  final Future<Map<String, Object?>> Function(List<String> args)? _runHelper;

  Future<Map<String, Object?>> helperRun(
    List<String> args, {
    Map<String, String>? environment,
  }) async {
    final run = _runHelper;
    // A fake that takes the environment (tests) sees it as well.
    if (run
        is Future<Map<String, Object?>> Function(
          List<String>, [
          Map<String, String>?,
        ])) {
      return run(args, environment);
    }
    if (run != null) return run(args);
    final r = await Process.run(helper, args, environment: environment);
    try {
      return (jsonDecode('${r.stdout}'.trim()) as Map).cast<String, Object?>();
    } on FormatException {
      return {
        'ok': false,
        'error': 'Accessibility helper failed: ${'${r.stderr}'.trim()}',
      };
    }
  }

  /// The single regular (non-background) Chrome app's process id.
  Future<int?> chromePid() async {
    final r = await helperRun(['chrome-pid']);
    return r['ok'] == true ? r['pid'] as int : null;
  }

  /// Why Chrome cannot be scripted (macOS Automation permission not
  /// granted, Chrome not answering), or null when it can. Reads only the
  /// number of windows.
  Future<String?> automationProblem(int pid) async {
    final r = await Process.run('/usr/bin/osascript', [
      '-l',
      'JavaScript',
      '-e',
      'function run(argv) { return Application(Number(argv[0])).windows.length; }',
      '$pid',
    ]);
    if (r.exitCode == 0) return null;
    final err = '${r.stderr}'.trim();
    return err.contains('-1743') || err.contains('Not authori')
        ? 'macOS Automation permission to control Google Chrome is not granted'
        : 'Chrome did not answer: $err';
  }

  /// Right after a tab is selected (and reloaded, if Chrome had unloaded
  /// it) the page is not yet visible or has no composer or profile
  /// control: that is waited out. A draft, a reply in progress, a dialog
  /// or a signed-out page with a composer is never waited out.
  static bool loading(Map<String, Object?> r) {
    if ('${r['error'] ?? ''}'.startsWith('No visible Chrome tab')) return true;
    final failed = {
      for (final c in ((r['checks'] as List?) ?? const []).cast<Map>())
        if (c['pass'] != true) '${c['check']}',
    };
    return failed.contains('composer_available') &&
        failed.every(
          (c) =>
              c == 'composer_available' ||
              c == 'composer_empty' ||
              c == 'signed_in',
        );
  }

  /// Inspects until the selected tab is visible and loaded, or the time is
  /// up; any other failed check returns at once.
  Future<Map<String, Object?>> awaitReady([
    String? url,
    Map<String, String>? environment,
  ]) async {
    final target = url ?? conversationUrl;
    final end = DateTime.now().add(readyTimeout);
    var r = await helperRun(['inspect', target], environment: environment);
    while (r['ok'] != true && loading(r) && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(poll);
      r = await helperRun(['inspect', target], environment: environment);
    }
    return r;
  }

  @override
  Future<DeliveryResult> deliver(
    String message,
    String marker,
    String projectId,
  ) async {
    try {
      return await attempt(
        message: message,
        marker: marker,
        projectId: projectId,
      );
    } finally {
      // Displays woken for this handoff go back to sleep.
      if (_woke) {
        _woke = false;
        await _power(['/usr/bin/pmset', 'displaysleepnow']);
      }
    }
  }

  /// Everything a delivery does except typing and Send (diagnostics),
  /// including the session check (and the opt-in wake).
  Future<DeliveryResult> rehearse() async {
    final blocked = await unavailable();
    if (blocked != null) {
      return DeliveryResult(
        submitted: false,
        retryable: true,
        error: 'Waiting: $blocked',
      );
    }
    try {
      return await attempt(message: '', marker: '', projectId: '', send: false);
    } finally {
      if (_woke) {
        _woke = false;
        await _power(['/usr/bin/pmset', 'displaysleepnow']);
      }
    }
  }

  Future<DeliveryResult> attempt({
    required String message,
    required String marker,
    required String projectId,
    bool send = true,
  }) async {
    // One conversation per delivery, even if the URL changes meanwhile.
    final url = conversationUrl;
    DeliveryResult notYet(
      String why, [
      List<Map<String, Object?>> checks = const [],
      Map<String, Object?>? restore,
    ]) => DeliveryResult(
      submitted: false,
      retryable: true,
      error: why,
      checks: checks,
      restore: restore,
    );
    final trusted = await helperRun(['trusted']);
    if (trusted['trusted'] != true) {
      return DeliveryResult(
        submitted: false,
        error:
            'Accessibility permission is missing for the program running the '
            'handoff agent.',
      );
    }
    final pid = await chromePid();
    if (pid == null) {
      return DeliveryResult(
        submitted: false,
        retryable: true,
        localUnavailable: true,
        error: 'Your Chrome is not running.',
      );
    }
    // Not wanted any more (already reviewed, continued, claim moved): the
    // Bridge window is not even brought forward.
    if (send) {
      final stop = await beforeSubmit?.call();
      if (stop != null) {
        lastRestore = null;
        return notYet('Not sent: $stop');
      }
    }
    // The user's context, to give back if the handoff does not go out:
    // front app, Chrome's front window and its selected tab (ids only).
    final frontPid = (await helperRun(['frontmost']))['pid'] as int?;
    final userFront = (await windows.list(
      pid,
      ManagedWindow.windowName,
    ))?.where((w) => w.index == 1).firstOrNull;
    final (target, why) = await managed.resolve(pid, url);
    if (target == null) {
      managed.note('unavailable', reason: why);
      return notYet('$why; the handoff waits (nothing is lost).');
    }
    final wid = target.window.id;
    final owned = <String, Object?>{
      'check': 'bridge_window',
      'pass': true,
      'evidence':
          'Bridge window $wid, tab ${target.tabId} (${target.how}); your '
          'windows and tabs are not used',
    };
    DeliveryResult? result;
    try {
      // Only a window's visible page is exposed to accessibility, and
      // typing (the fallback) needs Chrome in front: the Bridge window is
      // brought forward. After a confirmed submission it stays in front so
      // ChatGPT's completion report is visible; otherwise everything is
      // given back.
      await windows.front(pid, wid, target.tabId);
      final unique = await _uniqueFrame(pid, wid);
      if (unique != null) return notYet(unique, [owned]);
      final placed = await _verifyFront(pid, wid, target.tabId, url);
      if (placed.$2 != null) return notYet(placed.$2!, [owned]);
      final raised = await _raise(placed.$1!);
      if (raised != null) return notYet(raised, [owned]);
      final env = {...?_frameEnv(placed.$1!), ..._ownEnv};
      final check = await awaitReady(url, env);
      final checks = [
        owned,
        ...((check['checks'] as List?) ?? const []).cast<Map>().map(
          (c) => c.cast<String, Object?>(),
        ),
      ];
      // The composer holds the Bridge's own message (exactly, by digest)
      // and everything else is ready: the helper resumes or replaces it.
      if (check['ok'] != true && check['only_own_text'] != true) {
        final failed = [
          for (final c in checks)
            if (c['pass'] != true) '${c['check']}: ${c['evidence']}',
        ];
        return notYet(
          failed.isEmpty
              ? '${check['error'] ?? 'not ready'}'
              : 'not ready (${failed.join('; ')})',
          checks,
        );
      }
      managed.note('available');
      if (!send) return DeliveryResult(submitted: false, checks: checks);
      // Immediately before Send: the notification is still wanted, and the
      // Bridge window is still the one in front showing the conversation.
      final stop = await beforeSubmit?.call();
      if (stop != null) return notYet('Not sent: $stop', checks);
      final again = await _verifyFront(pid, wid, target.tabId, url);
      if (again.$2 != null) return notYet(again.$2!, checks);
      final still = await _raise(again.$1!);
      if (still != null) return notYet(still, checks);
      final r = await helperRun(
        [
          'submit',
          url,
          message,
          '$timeoutSeconds',
          marker,
          if (stateDir != null) ...[
            '$stateDir/chatgpt_handoff/control.json',
            '$stateDir/automation/$projectId.json',
          ],
        ],
        environment: {...?_frameEnv(again.$1!), ..._ownEnv},
      );
      return result = DeliveryResult(
        submitted: r['submitted'] == true,
        confirmed: r['message_confirmed'] == true,
        responseFinished: r['response_finished'] == true,
        retryable: r['submitted'] != true,
        checks: checks,
        error: r['ok'] == true ? null : '${r['error'] ?? 'not confirmed'}',
        ownTextLeft: r['own_text_left'] as String?,
        alreadyPosted: r['already_posted'] == true,
        superseded: r['superseded'] as String?,
        method: r['method'] as String?,
      );
    } finally {
      lastRestore = result != null && result.submitted && result.confirmed
          // Left in front once, for the report; never forced again.
          ? {
              'kept_in_front': true,
              'window_id': wid,
              'at': DateTime.now().toUtc().toIso8601String(),
            }
          // Not sent, blocked, or sent without confirmation (uncertain):
          // the user's context is given back.
          : await _restore(pid, wid, frontPid, userFront);
    }
  }

  /// The last focus restoration (the agent records it with the handoff).
  Map<String, Object?>? lastRestore;

  /// The Bridge window, in front, named, showing exactly [url]: its frame
  /// (for the helper), or why not.
  Future<(ChromeWindow?, String?)> _verifyFront(
    int pid,
    int wid,
    int tabId,
    String url,
  ) async {
    final ws = await windows.list(pid, ManagedWindow.windowName);
    final w = ws?.where((x) => x.id == wid).firstOrNull;
    final shown = w?.tabs.where((t) => t.$1 == w.activeTabId).firstOrNull;
    if (w == null || w.name != ManagedWindow.windowName) {
      return (
        null,
        'the Bridge window disappeared; it is made again next time',
      );
    }
    if (shown == null || shown.$2 != url) {
      return (null, 'the Bridge window does not show the conversation');
    }
    if (w.minimized) return (null, 'the Bridge window stayed minimized');
    if (w.bounds == null) return (null, 'the Bridge window has no frame');
    return (w, null);
  }

  static String _frame(ChromeWindow w) => w.bounds!.join(',');

  /// Brings exactly [w] to the front through the accessibility helper and
  /// verifies it is Chrome's focused or main window; null when it is, else
  /// why not.
  /// The helper finds the Bridge window by its frame, so no other window
  /// may share it (on 2026-10-27 the user's windows had exactly the Bridge
  /// window's frame and the wrong one was raised). Only the Bridge window
  /// is moved: inset until its frame is unique. Null when it is.
  Future<String?> _uniqueFrame(int pid, int wid) async {
    for (var inset = 0; inset <= 120; inset += 24) {
      final ws = await windows.list(pid, ManagedWindow.windowName);
      final mine = ws?.where((w) => w.id == wid).firstOrNull;
      final b = mine?.bounds;
      if (ws == null || b == null) return 'the Bridge window has no frame';
      bool near(List<num> o) =>
          o.length == 4 &&
          [
            for (var i = 0; i < 4; i++) (o[i] - b[i]).abs() <= 8,
          ].every((x) => x);
      final shared = ws.any(
        (w) => w.id != wid && w.bounds != null && near(w.bounds!),
      );
      if (!shared) return null;
      final moved = await windows.setBounds(pid, wid, [
        b[0] + 24,
        b[1] + 24,
        b[2] - 48,
        b[3] - 48,
      ]);
      if (!moved) {
        return 'the Bridge window shares its frame with another window and '
            'could not be moved';
      }
    }
    return 'the Bridge window\'s frame could not be made unique';
  }

  Future<String?> _raise(ChromeWindow w) async {
    final r = await helperRun(['raise', _frame(w)]);
    if (r['ok'] == true) return null;
    return 'the Bridge window could not be brought to the front '
        '(${r['error'] ?? 'focused ${r['focused']}, main ${r['main']}'})';
  }

  static Map<String, String>? _frameEnv(ChromeWindow w) =>
      w.bounds == null ? null : {'BRIDGE_WINDOW_FRAME': w.bounds!.join(',')};

  /// Gives the user's context back: their front Chrome window (with the
  /// tab it showed) and the app that was in front; reports what was
  /// verified afterwards.
  Future<Map<String, Object?>> _restore(
    int pid,
    int wid,
    int? frontPid,
    ChromeWindow? userFront,
  ) async {
    var raisedOk = true;
    if (userFront != null && userFront.id != wid) {
      // By frame; when the frame is shared (refused), by id.
      raisedOk =
          (userFront.bounds != null &&
              (await helperRun(['raise', _frame(userFront)]))['ok'] == true) ||
          await windows.raise(pid, userFront.id);
    }
    if (frontPid != null && frontPid != pid && frontPid > 0) {
      await helperRun(['activate', '$frontPid']);
    }
    final after = await windows.list(pid, ManagedWindow.windowName);
    final nowFront = after?.where((w) => w.index == 1).firstOrNull;
    final same = after?.where((w) => w.id == userFront?.id).firstOrNull;
    final nowApp = (await helperRun(['frontmost']))['pid'] as int?;
    final windowOk =
        userFront == null ||
        userFront.id == wid ||
        (raisedOk && same?.activeTabId == userFront.activeTabId);
    final appOk = frontPid == null || frontPid <= 0 || nowApp == frontPid;
    return {
      'restored': windowOk && appOk,
      'front_app_restored': appOk,
      'front_window_restored': windowOk,
      if (!appOk) 'app_detail': 'front app is pid $nowApp, was $frontPid',
      if (!windowOk)
        'window_detail':
            'Chrome front window is ${nowFront?.id}, was ${userFront.id}',
      'at': DateTime.now().toUtc().toIso8601String(),
    };
  }
}
