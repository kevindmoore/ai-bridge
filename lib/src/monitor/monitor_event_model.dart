import 'monitor_outcomes.dart';

export 'monitor_outcomes.dart' show ValidationOutcome;

/// Lines are numbered from 1; event `seq` = line * 100 + index within the
/// line. Sequence numbers are derived purely from the persisted stream, so
/// they are identical after a browser refresh or a bridge restart.
const seqPerLine = 100;

/// Characters of tool output kept inline in an event.
const detailLimit = 4000;

/// One dashboard log entry derived from a Claude Code stream event.
class MonitorEvent {
  MonitorEvent({
    required this.seq,
    required this.kind,
    required this.title,
    this.ts,
    this.cat,
    this.tool,
    this.target,
    this.status,
    this.detail,
    this.agent,
    this.id,
    this.ref,
    this.durMs,
    this.outcome,
    this.parent,
    this.outputChars,
    this.exitCode,
  });

  final int seq;

  /// session, message, tool, result, subagent, progress, final.
  final String kind;
  final String title;
  final String? ts, cat, tool, target, status, detail, agent, id, ref;
  final int? durMs;
  final ValidationOutcome? outcome;

  /// The subagent's Agent tool call id for events made inside a subagent.
  final String? parent;

  /// Full length of a tool result's output; [detail] holds a bounded tail
  /// and the rest can be paged from the stream file.
  final int? outputChars;

  /// Shell exit status: 0 for a successful Bash result, N from Claude
  /// Code's "Exit code N" error text; null when not reported.
  final int? exitCode;

  Map<String, Object?> toJson() => {
    'seq': seq,
    'kind': kind,
    'title': title,
    'ts': ?ts,
    'cat': ?cat,
    'tool': ?tool,
    'target': ?target,
    'status': ?status,
    'detail': ?detail,
    'agent': ?agent,
    'id': ?id,
    'ref': ?ref,
    'dur_ms': ?durMs,
    if (outcome != null) 'outcome': outcome!.toJson(),
    'parent': ?parent,
    'output_chars': ?outputChars,
    'exit_code': ?exitCode,
  };
}

/// Text of a tool_result `content` (string or text blocks).
String resultText(Object? content) {
  if (content is String) return content;
  if (content is List) {
    return content
        .whereType<Map>()
        .map((b) => b['text'])
        .whereType<String>()
        .join('\n');
  }
  return '';
}

String clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

String tailOf(String s, int n) => s.length <= n
    ? s
    : '…[${s.length - n} earlier characters omitted]\n${s.substring(s.length - n)}';
