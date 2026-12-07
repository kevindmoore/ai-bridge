import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../review/bridge_constants.dart';
import '../security/redact.dart';
import 'monitor_event_model.dart';
import 'monitor_tracker.dart';

/// Largest chunk returned per request when paging an artifact or output.
const pageChars = 64 * 1024;

/// The only files the dashboard can read: each execution's own records in
/// the bridge store, addressed by name, never by path.
Map<String, String> _artifactPaths(Execution e) => {
  'stream': e.stdoutPath,
  'stderr': e.stderrPath,
  'diff': e.diffPath,
  'evidence': e.evidencePath,
  'assignment': e.promptPath,
  'record': e.metaPath,
};

String _artifactLabel(String key, String? agent) {
  final agentName = agentDisplayName(agent);
  return switch (key) {
    'stream' => '$agentName event stream (JSON lines)',
    'stderr' => '$agentName stderr',
    'diff' => 'Full task diff',
    'evidence' => 'Bridge evidence (JSON)',
    'assignment' => 'Assignment text',
    'record' => 'Execution record',
    _ => key,
  };
}

List<Map<String, Object?>> artifactList(Execution e) => [
  for (final entry in _artifactPaths(e).entries)
    if (File(entry.value).existsSync())
      {
        'name': entry.key,
        'label': _artifactLabel(entry.key, e.agent),
        'bytes': File(entry.value).lengthSync(),
        'path': entry.value,
      },
];

/// A redacted page of artifact [name], or null for an unknown name.
Map<String, Object?>? readArtifact(Execution e, String name, int offset) {
  final path = _artifactPaths(e)[name];
  if (path == null) return null;
  final f = File(path);
  if (!f.existsSync()) return {'name': name, 'exists': false};
  final length = f.lengthSync();
  final start = offset.clamp(0, length);
  final raf = f.openSync();
  try {
    raf.setPositionSync(start);
    final bytes = raf.readSync((length - start).clamp(0, pageChars));
    final text = utf8.decode(bytes, allowMalformed: true);
    final next = start + bytes.length;
    return {
      'name': name,
      'offset': start,
      'next_offset': next < length ? next : null,
      'total_bytes': length,
      'text': redact(text),
    };
  } finally {
    raf.closeSync();
  }
}

/// A page of the full output of the tool result that produced event [seq]
/// (inline events keep only a bounded tail).
Map<String, Object?>? readToolOutput(ExecutionTracker t, int seq, int offset) {
  final line = t.lineText(seq ~/ seqPerLine);
  if (line == null) return null;
  final Object? d;
  try {
    d = jsonDecode(line);
  } on FormatException {
    return null;
  }
  final content = (d is Map ? d['message'] as Map? : null)?['content'];
  if (content is! List) return null;
  final results = content
      .whereType<Map>()
      .where((b) => b['type'] == 'tool_result')
      .toList();
  final index = seq % seqPerLine;
  if (index >= results.length) return null;
  final text = redact(resultText(results[index]['content']));
  final start = offset.clamp(0, text.length);
  final end = (start + pageChars).clamp(0, text.length);
  return {
    'seq': seq,
    'offset': start,
    'next_offset': end < text.length ? end : null,
    'total_chars': text.length,
    'text': text.substring(start, end),
  };
}
