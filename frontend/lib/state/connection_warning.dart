import 'package:signals_flutter/signals_flutter.dart';

/// One background attempt to reach the Bridge (a read, a stream open, a poll). Its result counts
/// only if nothing newer settled the question while it was in flight.
typedef ConnectionAttempt = ({int seq, int epoch});

/// When the Monitor may tell the owner that the background connection to the Bridge is failing:
/// only after [grace] of continuous failure while the page is visible. A hidden page shows and
/// accumulates nothing; coming back starts a fresh count with a fresh read; the first success
/// clears the warning; an answer that is older than what already settled the question is ignored.
/// Failures of something the owner just did (save, approve, sign in, permission) are not routed
/// here: they stay immediate.
///
/// It holds no timer of its own: it remembers when the failure began, and [evaluate] (called
/// about once a second by the app, or by a test with its own clock) decides whether [grace] has
/// passed.
class ConnectionWarning {
  ConnectionWarning({
    this.grace = const Duration(seconds: 10),
    DateTime Function()? now,
  }) : _now = now ?? DateTime.now;

  final Duration grace;
  final DateTime Function() _now;

  /// True once the background connection has been failing continuously for [grace] while visible.
  final warn = signal(false);

  int _seq = 0, _settled = 0, _lastFailed = 0, _epoch = 0;
  bool _visible = true;
  DateTime? _since;

  ConnectionAttempt begin() => (seq: ++_seq, epoch: _epoch);

  bool _stale(ConnectionAttempt a) => a.epoch != _epoch || a.seq <= _settled;

  /// A background attempt failed. Starts (or continues) the count; ignored while hidden or when
  /// the attempt is older than a success that already settled it.
  void failed(ConnectionAttempt attempt) {
    if (!_visible || _stale(attempt)) {
      return;
    }
    if (attempt.seq > _lastFailed) {
      _lastFailed = attempt.seq;
    }
    _since ??= _now();
    evaluate();
  }

  /// The Bridge answered. With an [attempt], an answer that began before a later failure or after
  /// a hide is stale and ignored; without one (a live event arrived) it is fresh now.
  void recovered([ConnectionAttempt? attempt]) {
    if (attempt != null && (_stale(attempt) || attempt.seq < _lastFailed)) {
      return;
    }
    final upTo = attempt?.seq ?? ++_seq;
    if (upTo > _settled) {
      _settled = upTo;
    }
    _since = null;
    warn.value = false;
  }

  /// Shows the warning once the failure has lasted [grace] without a break while visible.
  void evaluate() {
    final since = _since;
    if (_visible &&
        since != null &&
        !warn.peek() &&
        _now().difference(since) >= grace) {
      warn.value = true;
    }
  }

  /// The page is no longer visible: hide the warning and forget the count. Answers to attempts
  /// begun before this are stale from now on.
  void hide() {
    _visible = false;
    _epoch++;
    _settled = _seq;
    _since = null;
    warn.value = false;
  }

  /// The page is visible again. Nothing is shown from before; the caller re-reads at once, and
  /// that read's failure starts a new count.
  void show() => _visible = true;

  void dispose() => warn.dispose();
}
