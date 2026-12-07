import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import 'monitor_events.dart';
import 'monitor_metrics.dart';

/// Events kept in memory per execution for replay to (re)connecting
/// browsers; older ones are fetched on demand by re-parsing the file.
const replayBufferSize = 1500;

/// Most bytes consumed per catch-up, so one huge burst cannot stall the
/// server; the rest is read on the next tick.
const _maxReadBytes = 8 * 1024 * 1024;

/// Follows one execution's persisted `claude_stream.jsonl`, reading only
/// bytes appended since the last call. Partial lines (and partial UTF-8
/// sequences) are carried over until their newline arrives.
class ExecutionTracker {
  ExecutionTracker(
    this.execution,
    this.projectRoot, {
    this.extraTests = const [],
  }) : _parser = EventParser(projectRoot: projectRoot, extraTests: extraTests);

  final Execution execution;
  final String projectRoot;
  final List<RegExp> extraTests;
  EventParser _parser;
  ExecutionMetrics metrics = ExecutionMetrics();
  final ListQueue<MonitorEvent> _buffer = ListQueue();
  final StreamController<MonitorEvent> _out = StreamController.broadcast();
  final List<int> _partial = [];
  int _offset = 0;
  int _lineNo = 0;
  int lastSeq = 0;

  /// Byte range of each complete line, for paging one tool output.
  final List<int> _lineStarts = [];
  final List<int> _lineEnds = [];
  int _curLineStart = 0;

  /// True once the replay buffer has discarded old events.
  bool _dropped = false;

  /// Incremented when the stream file was replaced (resume fallback), so
  /// clients know to discard what they have.
  int generation = 0;
  int subscribers = 0;

  Stream<MonitorEvent> get events => _out.stream;
  int get bytesRead => _offset;
  int get lines => _lineNo;
  int get malformedLines => _parser.malformedLines;
  int? get earliestBufferedSeq => _buffer.isEmpty ? null : _buffer.first.seq;

  /// Reads newly appended bytes. Returns true when new events were produced.
  bool catchUp({bool flushPartial = false}) {
    final file = File(execution.stdoutPath);
    if (!file.existsSync()) return false;
    final length = file.lengthSync();
    if (length < _offset) _reset();
    var produced = false;
    if (length > _offset) {
      final raf = file.openSync();
      try {
        raf.setPositionSync(_offset);
        final chunk = raf.readSync(
          (length - _offset) > _maxReadBytes ? _maxReadBytes : length - _offset,
        );
        final base = _offset;
        _offset += chunk.length;
        var start = 0;
        for (var i = 0; i < chunk.length; i++) {
          if (chunk[i] != 10) continue;
          _partial.addAll(chunk.sublist(start, i));
          _lineStarts.add(_curLineStart);
          _lineEnds.add(base + i);
          _curLineStart = base + i + 1;
          produced |= _line();
          start = i + 1;
        }
        _partial.addAll(chunk.sublist(start));
      } finally {
        raf.closeSync();
      }
    }
    if (flushPartial && _partial.isNotEmpty) {
      _lineStarts.add(_curLineStart);
      _lineEnds.add(_offset);
      _curLineStart = _offset;
      produced |= _line();
    }
    return produced;
  }

  bool _line() {
    _lineNo++;
    final text = utf8.decode(_partial, allowMalformed: true);
    _partial.clear();
    final events = _parser.parseLine(text, _lineNo);
    for (final e in events) {
      metrics.apply(e);
      _buffer.add(e);
      if (_buffer.length > replayBufferSize) {
        _buffer.removeFirst();
        _dropped = true;
      }
      lastSeq = e.seq;
      _out.add(e);
    }
    return events.isNotEmpty;
  }

  void _reset() {
    generation++;
    _offset = 0;
    _lineNo = 0;
    lastSeq = 0;
    _partial.clear();
    _buffer.clear();
    _lineStarts.clear();
    _lineEnds.clear();
    _curLineStart = 0;
    _dropped = false;
    _parser = EventParser(projectRoot: projectRoot, extraTests: extraTests);
    metrics = ExecutionMetrics();
  }

  /// Buffered events after [seq]. `gap` is true when events between [seq]
  /// and the buffer start are no longer in memory (use [before] for them).
  ({List<MonitorEvent> events, bool gap}) after(int seq, {int limit = 600}) {
    final list = _buffer.where((e) => e.seq > seq).toList();
    final gap = _dropped && seq < (earliestBufferedSeq ?? 0);
    final trimmed = list.length > limit;
    return (
      events: trimmed ? list.sublist(list.length - limit) : list,
      gap: gap || trimmed,
    );
  }

  /// Up to [limit] events with sequence below [seq], re-derived from the
  /// file (tool results need their tool calls, so parsing starts at line 1).
  /// Only used on demand when a user scrolls back past the buffer.
  Future<List<MonitorEvent>> before(int seq, {int limit = 200}) async {
    final buffered = _buffer.where((e) => e.seq < seq).toList();
    if (buffered.length >= limit || !_dropped) {
      return buffered.length > limit
          ? buffered.sublist(buffered.length - limit)
          : buffered;
    }
    final parser = EventParser(
      projectRoot: projectRoot,
      extraTests: extraTests,
    );
    final window = ListQueue<MonitorEvent>();
    var lineNo = 0;
    final lines = File(execution.stdoutPath)
        .openRead(0, _offset)
        .transform(utf8.decoder)
        .transform(const LineSplitter());
    await for (final line in lines) {
      lineNo++;
      if (lineNo * seqPerLine >= seq) break;
      for (final e in parser.parseLine(line, lineNo)) {
        if (e.seq >= seq) break;
        window.add(e);
        if (window.length > limit) window.removeFirst();
      }
    }
    return window.toList();
  }

  /// Raw text of stream line [lineNo] (1-based), read from disk.
  String? lineText(int lineNo) {
    if (lineNo < 1 || lineNo > _lineStarts.length) return null;
    final raf = File(execution.stdoutPath).openSync();
    try {
      raf.setPositionSync(_lineStarts[lineNo - 1]);
      final bytes = raf.readSync(
        _lineEnds[lineNo - 1] - _lineStarts[lineNo - 1],
      );
      return utf8.decode(bytes, allowMalformed: true);
    } finally {
      raf.closeSync();
    }
  }

  /// When the stream file last grew (survives bridge restarts).
  DateTime? get lastWrite {
    final f = File(execution.stdoutPath);
    return f.existsSync() ? f.lastModifiedSync().toUtc() : null;
  }

  void close() => _out.close();
}
