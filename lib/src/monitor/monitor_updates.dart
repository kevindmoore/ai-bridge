import 'monitor_event_model.dart';

/// Readable updates kept per execution; older ones stay in the activity log.
const maxUpdates = 60;

/// Short plain-English progress updates derived from the same parsed
/// events as the activity log. Only meaningful events produce an update;
/// runs of reads and searches, consecutive file edits and consecutive
/// Claude messages are folded into one entry that is updated in place, so
/// a busy run does not flood the list. Fed by [ExecutionMetrics] after its
/// duplicate checks, so a replayed stream produces identical updates.
class ProgressFeed {
  final List<Map<String, Object?>> _entries = [];
  final Map<String, MonitorEvent> _calls = {};
  int total = 0;

  /// The newest real progress: a file edited, a check finished with a
  /// result, a subagent finished, a turn ended. Reading, thinking and
  /// heartbeats are activity, not progress.
  String? lastProgressAt;
  String? lastProgress;

  List<Map<String, Object?>> get entries => List.unmodifiable(_entries);

  /// [e] is a fresh tool call or result (never a duplicate).
  void apply(MonitorEvent e) {
    switch (e.kind) {
      case 'tool':
        if (e.id != null) _calls[e.id!] = e;
        // Reads, searches and ordinary shell commands of the main session
        // fold into one running count (checks get their own update).
        final key = switch (e.cat) {
          'read' || 'search' || 'web' => 'reads',
          'bash' => 'commands',
          _ => null,
        };
        if (e.agent == null && key != null) {
          _work(e, (entry) => entry[key] = (entry[key] as int? ?? 0) + 1);
        }
      case 'result':
        final call = e.ref == null ? null : _calls.remove(e.ref);
        if (call == null) return;
        _result(call, e);
      case 'subagent':
        if (e.status == 'running') {
          _add(e, 'subagent', 'Subagent started: ${_short(e.target)}');
        } else {
          final ok = e.status == 'ok';
          _add(
            e,
            'subagent',
            ok ? 'Subagent finished' : 'Subagent failed',
            tone: ok ? 'ok' : 'err',
          );
          _progress(e, ok ? 'Subagent finished' : 'Subagent failed');
        }
      case 'message':
        if (e.agent != null) return;
        final text = _firstSentence(e.detail ?? e.title);
        if (text.isEmpty) return;
        _work(e, (entry) => entry['message'] = text);
      case 'final':
        final ok = e.status != 'error';
        _add(
          e,
          'final',
          ok ? 'Agent ended a turn' : 'Agent reported an error',
          tone: ok ? null : 'err',
        );
        _progress(e, 'Turn ended');
    }
  }

  void _result(MonitorEvent call, MonitorEvent r) {
    if (r.status == 'denied') {
      _add(
        r,
        'denied',
        'Blocked by permissions: ${_short(call.target)}',
        tone: 'warn',
      );
      return;
    }
    final cat = call.cat;
    if (cat == 'edit' && r.status != 'error') {
      final file = _short(call.target, 60);
      _fold(
        'edit',
        r,
        (n) => n == 1 ? 'Edited $file' : 'Edited $n files',
        update: (entry) {
          final files = (entry['files'] as List<String>?) ?? <String>[];
          if (!files.contains(file)) files.add(file);
          entry['files'] = files;
          entry['count'] = files.length;
        },
      );
      _progress(r, 'Edited $file');
      return;
    }
    if (!const {'test', 'validate', 'build'}.contains(cat)) return;
    final kind = cat == 'test' ? 'Tests' : (cat == 'build' ? 'Build' : 'Check');
    final o = r.outcome;
    // Only the counts the tool itself reported; none are filled in.
    final parts = [
      if (o?.passed != null) '${o!.passed} passed',
      if (o?.failed != null) '${o!.failed} failed',
      if (o?.skipped != null) '${o!.skipped} skipped',
    ];
    final counts = parts.isEmpty ? '' : ' (${parts.join(', ')})';
    final (text, tone) = switch (o?.status) {
      'passed' => ('$kind passed$counts', 'ok'),
      'failed' => ('$kind failed$counts', 'err'),
      'command_error' => ('$kind command did not run cleanly', 'warn'),
      'cancelled' => ('$kind run cancelled', 'warn'),
      _ => ('$kind finished; outcome not verified', null),
    };
    _add(r, 'check', '$text: ${_short(call.target, 90)}', tone: tone);
    if (o?.verified == true) _progress(r, text);
  }

  /// Claude's narration, reads, searches and ordinary commands between two
  /// meaningful events are one entry: the latest thing Claude said, with
  /// running counts.
  void _work(MonitorEvent e, void Function(Map<String, Object?>) update) =>
      _fold(
        'work',
        e,
        (_) => '',
        update: update,
        describe: (entry) {
          final r = entry['reads'] as int? ?? 0;
          final c = entry['commands'] as int? ?? 0;
          final counts = [
            if (r > 0) '$r ${r == 1 ? 'read or search' : 'reads and searches'}',
            if (c > 0) '$c shell command${c == 1 ? '' : 's'}',
          ].join(', ');
          final said = entry['message'];
          if (said == null) return 'Investigating: $counts';
          return counts.isEmpty ? 'Agent: $said' : 'Agent: $said ($counts)';
        },
      );

  void _progress(MonitorEvent e, String text) {
    if (e.ts == null) return;
    lastProgressAt = e.ts;
    lastProgress = text;
  }

  void _add(MonitorEvent e, String kind, String text, {String? tone}) {
    total++;
    _entries.add({
      'seq': e.seq,
      'ts': e.ts,
      'kind': kind,
      'text': text,
      'tone': ?tone,
      if (e.agent != null) 'agent': e.agent,
    });
    if (_entries.length > maxUpdates) _entries.removeAt(0);
  }

  /// Extends the newest entry when it is of the same [kind], else adds one.
  void _fold(
    String kind,
    MonitorEvent e,
    String Function(int count) text, {
    void Function(Map<String, Object?> entry)? update,
    String Function(Map<String, Object?> entry)? describe,
  }) {
    String render(Map<String, Object?> entry) =>
        describe != null ? describe(entry) : text(entry['count'] as int);
    final last = _entries.lastOrNull;
    if (last != null && last['kind'] == kind) {
      last['last_seq'] = e.seq;
      last['ts'] = e.ts ?? last['ts'];
      if (update != null) {
        update(last);
      } else {
        last['count'] = (last['count'] as int? ?? 1) + 1;
      }
      last['text'] = render(last);
      return;
    }
    _add(e, kind, '');
    final entry = _entries.last..['count'] = 1;
    update?.call(entry);
    entry['text'] = render(entry);
  }

  static String _short(String? s, [int n = 120]) {
    final v = (s ?? '').trim();
    final slash = v.lastIndexOf('/');
    final shown = v.startsWith('/') && slash > 0 ? v.substring(slash + 1) : v;
    return clip(shown, n);
  }

  static String _firstSentence(String s) {
    final line = s.trim().split('\n').first.trim();
    final end = line.indexOf(RegExp(r'[.!?](\s|$)'));
    return clip(end > 0 ? line.substring(0, end + 1) : line, 140);
  }
}
