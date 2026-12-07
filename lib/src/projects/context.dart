import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../security/paths.dart';
import 'git.dart';

const _fullFileLimit = 12000;
const _sectionLimit = 24000;
final _heading = RegExp(r'^(#{1,4})\s+(.*)$');

/// Builds the bounded project briefing returned by `get_project_context`.
///
/// Large instruction files are returned as a heading outline; a single
/// section can then be requested by heading so the response stays small.
Future<Map<String, Object?>> projectContext(
  ProjectConfig project,
  Git git, {
  String? section,
  String? file,
}) async {
  final result = <String, Object?>{
    'project': {'id': project.id, 'name': project.name},
  };

  if (section != null) {
    final files = file != null ? [file] : project.instructionFiles;
    if (file != null &&
        !project.instructionFiles.contains(file) &&
        !project.contextFiles.contains(file)) {
      throw PathDeniedException(
        '"$file" is not a configured instruction or context file.',
      );
    }
    for (final rel in files) {
      final text = _read(project, rel);
      if (text == null) continue;
      final found = _section(text, section);
      if (found != null) {
        result['section'] = {
          'file': rel,
          'heading': found.$1,
          'start_line': found.$2,
          ..._bounded(found.$3, _sectionLimit),
        };
        return result;
      }
    }
    result['section'] = {
      'error': 'No heading containing "$section" in ${files.join(', ')}.',
    };
    return result;
  }

  result['instructions'] = [
    for (final rel in project.instructionFiles) _describeFile(project, rel),
  ];
  if (project.contextFiles.isNotEmpty) {
    result['context_files'] = [
      for (final rel in project.contextFiles) _describeFile(project, rel),
    ];
  }
  result['git'] = await git.summary();
  result['testing'] = {
    if (project.testingNotes != null) 'notes': project.testingNotes,
    'bridge_verify_commands': [
      for (final c in project.verifyCommands) c.join(' '),
    ],
    'bridge_verify_note': project.verifyCommands.isEmpty
        ? 'No bridge-run verification commands are configured; test evidence '
              'comes from the commands Claude Code ran (observed in its '
              'transcript) and from STATUS.md.'
        : 'The bridge runs these commands itself after each task and reports '
              'their exit codes as verified evidence.',
  };
  result['claude_settings'] = {
    'permission_mode': project.claude.permissionMode,
    'max_duration_minutes': project.claude.maxDurationMinutes,
    'model': project.claude.model ?? 'Claude Code default',
    'disallowed_tools': project.claude.disallowedTools,
  };
  return result;
}

String? _read(ProjectConfig project, String rel) {
  final path = resolveInside(project.path, rel);
  final f = File(path);
  if (!f.existsSync()) return null;
  return utf8.decode(f.readAsBytesSync(), allowMalformed: true);
}

Map<String, Object?> _describeFile(ProjectConfig project, String rel) {
  final String? text;
  try {
    text = _read(project, rel);
  } on PathDeniedException catch (e) {
    return {'file': rel, 'error': e.message};
  }
  if (text == null) return {'file': rel, 'exists': false};
  if (text.length <= _fullFileLimit) {
    return {'file': rel, 'complete': true, 'text': text};
  }
  final outline = <String>[];
  final lines = text.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final m = _heading.firstMatch(lines[i]);
    if (m != null) outline.add('L${i + 1} ${m.group(1)} ${m.group(2)}');
  }
  return {
    'file': rel,
    'complete': false,
    'char_count': text.length,
    'line_count': lines.length,
    'note':
        'File is ${text.length} characters, so only its outline is '
        'returned. Call get_project_context with section="<heading text>" '
        'to read one section. Claude Code reads the whole file itself.',
    'outline': outline,
  };
}

(String, int, String)? _section(String text, String query) {
  final lines = text.split('\n');
  final q = query.toLowerCase();
  for (var i = 0; i < lines.length; i++) {
    final m = _heading.firstMatch(lines[i]);
    if (m == null || !m.group(2)!.toLowerCase().contains(q)) continue;
    final level = m.group(1)!.length;
    var end = lines.length;
    for (var j = i + 1; j < lines.length; j++) {
      final n = _heading.firstMatch(lines[j]);
      if (n != null && n.group(1)!.length <= level) {
        end = j;
        break;
      }
    }
    return (m.group(2)!, i + 1, lines.sublist(i, end).join('\n'));
  }
  return null;
}

Map<String, Object?> _bounded(String text, int limit) => text.length <= limit
    ? {'complete': true, 'text': text}
    : {
        'complete': false,
        'truncation_notice':
            'Section is ${text.length} characters; first $limit returned. '
            'Request a narrower sub-heading for the rest.',
        'text': text.substring(0, limit),
      };
