import 'dart:convert';
import 'dart:io';

import '../claude/transcript.dart' show unwrapAgyCommandOutput;
import '../execution/execution.dart';
import '../monitor/monitor_events.dart';
import '../security/redact.dart';

/// Characters of tool output kept per event in memory; the full output is
/// re-read from the stream file on request.
const _keptOutput = 3000;

/// Event tags a client can filter on. One event can carry several (a failed
/// test run is `test`, `shell`, `tool_call` and `error`).
const reviewEventTypes = [
  'message',
  'tool_call',
  'file_edit',
  'file_read',
  'shell',
  'test',
  'check',
  'error',
  'permission_denial',
  'subagent',
  'session',
  'finalization',
];

/// One reviewable step of an execution: a tool call merged with its result,
/// a Claude message, a subagent event, a turn end, or a bridge lifecycle
/// event. [seq] is derived from the persisted stream (line * 100 + index),
/// so ids are identical across refreshes and bridge restarts.
class ReviewEvent {
  ReviewEvent(this.seq, this.kind, this.title);

  final int seq;
  final String kind;
  final String title;
  String? ts, tool, cat, target, status, agent, input, output, toolUseId;
  int? exitCode, durMs, outputChars, resultSeq;
  ValidationOutcome? outcome;

  String get id => 'ev_$seq';

  Set<String> get types {
    final t = <String>{};
    switch (kind) {
      case 'message':
        t.add('message');
      case 'subagent':
        t.add('subagent');
      case 'session':
        t.add('session');
      case 'final' || 'lifecycle':
        t.add('finalization');
      case 'tool':
        t.add('tool_call');
        if (tool == 'Agent' || tool == 'Task') t.add('subagent');
        if (cat == 'edit') t.add('file_edit');
        if (cat == 'read') t.add('file_read');
        if (tool == 'Bash') t.add('shell');
        if (cat == 'test') t.add('test');
        if (cat == 'validate' || cat == 'build') t.add('check');
    }
    if (agent != null) t.add('subagent');
    if (status == 'denied') t.add('permission_denial');
    if (severity == 'error') t.add('error');
    return t;
  }

  /// error: a failed tool, command, check or turn; warning: a permission
  /// denial, a cancelled or unknown check; info otherwise.
  String get severity {
    final o = outcome?.status;
    if (status == 'error' || o == 'failed' || o == 'command_error') {
      return 'error';
    }
    if (status == 'denied' || o == 'cancelled' || o == 'unknown') {
      return 'warning';
    }
    return 'info';
  }

  Map<String, Object?> toJson({int outputLimit = 1500}) {
    String? limited(String? s) => s == null || s.length <= outputLimit
        ? s
        : '…[${s.length - outputLimit} earlier characters omitted]\n'
              '${s.substring(s.length - outputLimit)}';
    return {
      'id': id,
      'seq': seq,
      'kind': kind,
      'types': types.toList(),
      'severity': severity,
      'title': title,
      'ts': ?ts,
      'tool': ?tool,
      'target': ?target,
      'status': ?status,
      'exit_code': ?exitCode,
      'duration_ms': ?durMs,
      if (outcome != null) 'outcome': outcome!.toJson(),
      'subagent': ?agent,
      'input': ?input,
      'output': limited(output),
      'output_chars': ?outputChars,
      if (outputChars != null && outputChars! > (output?.length ?? 0))
        'full_output': 'get_execution_events with event_id="$id"',
    };
  }
}

/// All events of one execution, read incrementally from its persisted
/// `claude_stream.jsonl`. Only appended bytes are parsed on each call, so a
/// long-running execution is never rescanned from the start.
class ReviewEventIndex {
  ReviewEventIndex(this.execution, this.projectRoot, this.extraTests)
    : _parser = EventParser(projectRoot: projectRoot, extraTests: extraTests);

  final Execution execution;
  final String projectRoot;
  final List<RegExp> extraTests;
  EventParser _parser;
  final List<ReviewEvent> events = [];
  final Map<String, ReviewEvent> _byToolId = {};
  final List<int> _partial = [];
  final Map<int, (int, int)> _lineRanges = {};
  int _offset = 0;
  int _lineNo = 0;
  int _lineStart = 0;

  int get lines => _lineNo;

  void catchUp() {
    final file = File(execution.stdoutPath);
    if (!file.existsSync()) return;
    final length = file.lengthSync();
    if (length < _offset) _reset(); // Replaced after a resume fallback.
    if (length > _offset) {
      final raf = file.openSync();
      try {
        raf.setPositionSync(_offset);
        final chunk = raf.readSync(length - _offset);
        final base = _offset;
        _offset = length;
        var start = 0;
        for (var i = 0; i < chunk.length; i++) {
          if (chunk[i] != 10) continue;
          _partial.addAll(chunk.sublist(start, i));
          _line(_lineStart, base + i);
          _lineStart = base + i + 1;
          start = i + 1;
        }
        _partial.addAll(chunk.sublist(start));
      } finally {
        raf.closeSync();
      }
    }
    if (!isActive(execution.state) && _partial.isNotEmpty) {
      _line(_lineStart, _offset);
      _lineStart = _offset;
    }
  }

  void _reset() {
    _parser = EventParser(projectRoot: projectRoot, extraTests: extraTests);
    events.clear();
    _byToolId.clear();
    _partial.clear();
    _lineRanges.clear();
    _offset = 0;
    _lineNo = 0;
    _lineStart = 0;
  }

  void _line(int start, int end) {
    _lineNo++;
    final text = utf8.decode(_partial, allowMalformed: true);
    _partial.clear();
    for (final m in _parser.parseLine(text, _lineNo)) {
      if (m.kind == 'progress') continue;
      if (m.kind == 'result') {
        final call = _byToolId[m.ref];
        if (call != null) {
          _lineRanges[_lineNo] = (start, end);
          _applyResult(call, m);
          continue;
        }
      }
      final r = ReviewEvent(m.seq, m.kind, m.title)
        ..ts = m.ts
        ..tool = m.tool
        ..cat = m.cat
        ..target = m.target
        ..status = m.status
        ..agent = m.agent
        ..toolUseId = m.id;
      if (m.kind == 'tool') {
        r.input = m.detail;
        if (m.id != null) _byToolId[m.id!] = r;
      } else if (m.kind == 'result') {
        _lineRanges[_lineNo] = (start, end);
        _applyResult(r, m);
      } else {
        r.output = _keep(m.detail);
      }
      events.add(r);
    }
  }

  void _applyResult(ReviewEvent call, MonitorEvent m) {
    call
      ..status = m.status
      ..exitCode = m.exitCode
      ..durMs = m.durMs
      ..outcome = m.outcome
      ..outputChars = m.outputChars
      ..resultSeq = m.seq
      ..output = _keep(m.detail);
  }

  static String? _keep(String? s) => s == null || s.length <= _keptOutput
      ? s
      : '…[${s.length - _keptOutput} earlier characters omitted]\n'
            '${s.substring(s.length - _keptOutput)}';

  /// Full (redacted) output of one tool call, paged by character offset.
  /// Read output is never returned (file contents go through
  /// get_project_file, which applies the project file rules).
  Map<String, Object?>? fullOutput(ReviewEvent ev, int offset, int limit) {
    final seq = ev.resultSeq;
    if (seq == null || ev.tool == 'Read') return null;
    final range = _lineRanges[seq ~/ seqPerLine];
    if (range == null) return null;
    final raf = File(execution.stdoutPath).openSync();
    String line;
    try {
      raf.setPositionSync(range.$1);
      line = utf8.decode(
        raf.readSync(range.$2 - range.$1),
        allowMalformed: true,
      );
    } finally {
      raf.closeSync();
    }
    final Object? d;
    try {
      d = jsonDecode(line);
    } on FormatException {
      return null;
    }
    if (d is Map && d['event'] == 'step_update') {
      final step = d['step_update'];
      if (step is! Map) return null;
      final info = step['tool_info'] is Map ? step['tool_info'] as Map : const {};
      final rawOut = info['output'] as String? ?? '';
      final errMsg = (info['error'] as Map?)?['message'] as String?;
      final unwrapped = unwrapAgyCommandOutput(rawOut);
      final combined = [
        if (unwrapped.isNotEmpty) unwrapped,
        if (errMsg != null && errMsg.isNotEmpty) errMsg,
      ].join('\n');
      final text = redact(combined);
      final start = offset.clamp(0, text.length);
      final end = (start + limit).clamp(0, text.length);
      return {
        'total_chars': text.length,
        'offset': start,
        'next_offset': end < text.length ? end : null,
        'text': text.substring(start, end),
      };
    }
    final content = ((d as Map)['message'] as Map?)?['content'];
    if (content is! List) return null;
    for (final b in content.whereType<Map>()) {
      if (b['type'] != 'tool_result' || b['tool_use_id'] != ev.toolUseId) {
        continue;
      }
      final text = redact(resultText(b['content']));
      final start = offset.clamp(0, text.length);
      final end = (start + limit).clamp(0, text.length);
      return {
        'total_chars': text.length,
        'offset': start,
        'next_offset': end < text.length ? end : null,
        'text': text.substring(start, end),
      };
    }
    return null;
  }
}
