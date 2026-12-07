import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import '../config.dart';
import '../security/paths.dart';

/// Default maximum STATUS.md characters returned in one response. Larger
/// files are paged with an explicit notice, never cut silently.
const statusPageChars = 60000;

final _labelPattern = RegExp(r'^\s*(?:[-*]\s+)?\*\*(.+?)\*\*');
final _headingPattern = RegExp(r'^(#{1,6})\s+(.*)$');
final _attentionPattern = RegExp(
  r'unresolved|remaining|blocker|blocking|finding|regression|fail|'
  r'not verified|unverified|next action|authori[sz]ation|evidence|tests?\b',
  caseSensitive: false,
);

class StatusSnapshot {
  StatusSnapshot({
    required this.relativePath,
    required this.exists,
    this.text,
    this.sha256,
    this.modified,
  });

  final String relativePath;
  final bool exists;
  final String? text;
  final String? sha256;
  final DateTime? modified;

  static StatusSnapshot read(ProjectConfig project) {
    final path = resolveInside(project.path, project.statusFile);
    final file = File(path);
    if (!file.existsSync()) {
      return StatusSnapshot(relativePath: project.statusFile, exists: false);
    }
    final bytes = file.readAsBytesSync();
    return StatusSnapshot(
      relativePath: project.statusFile,
      exists: true,
      text: utf8.decode(bytes, allowMalformed: true),
      sha256: crypto.sha256.convert(bytes).toString(),
      modified: file.lastModifiedSync(),
    );
  }
}

/// Structured view of a STATUS.md file: the full text (paged when very
/// large), the latest entry headline, its labelled sections and the lines
/// that mention open issues, failures, evidence or next actions.
Map<String, Object?> describeStatus(
  StatusSnapshot snap, {
  int offset = 0,
  int maxChars = statusPageChars,
}) {
  if (!snap.exists) {
    return {
      'path': snap.relativePath,
      'exists': false,
      'note': '${snap.relativePath} does not exist in this project.',
    };
  }
  final text = snap.text!;
  final lines = text.split('\n');
  String? headline;
  final sections = <Map<String, Object>>[];
  final attention = <String>[];
  for (var i = 0; i < lines.length; i++) {
    final line = lines[i];
    final heading = _headingPattern.firstMatch(line);
    final label = _labelPattern.firstMatch(line);
    if (heading != null && heading.group(1)!.length > 1) {
      sections.add({'line': i + 1, 'title': heading.group(2)!.trim()});
      headline ??= heading.group(2)!.trim();
    } else if (label != null) {
      final title = label.group(1)!.trim();
      // The first top-level bold bullet is the most recent entry headline.
      if (headline == null &&
          line.trimLeft().startsWith('- **') &&
          !line.startsWith(' ')) {
        headline = title;
      } else {
        sections.add({'line': i + 1, 'title': _clip(title, 120)});
      }
    }
    if (_attentionPattern.hasMatch(line) && line.trim().isNotEmpty) {
      attention.add('L${i + 1}: ${_clip(line.trim(), 240)}');
    }
  }

  final start = offset.clamp(0, text.length);
  final end = (start + maxChars).clamp(0, text.length);
  final complete = start == 0 && end == text.length;
  return {
    'path': snap.relativePath,
    'exists': true,
    'line_count': lines.length,
    'char_count': text.length,
    'sha256': snap.sha256,
    'last_modified': snap.modified?.toUtc().toIso8601String(),
    'latest_entry_headline': headline,
    'sections': sections,
    'attention_lines': attention.take(60).toList(),
    if (attention.length > 60)
      'attention_lines_note':
          '${attention.length - 60} more matching lines '
          'are in the full text.',
    'complete': complete,
    if (!complete)
      'truncation_notice':
          'STATUS text is paged: characters $start-$end of '
          '${text.length}. Call get_project_status again with '
          'offset=$end for the rest.',
    'text': text.substring(start, end),
  };
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';
