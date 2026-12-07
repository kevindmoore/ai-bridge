import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import '../security/paths.dart';
import 'review_events.dart';

/// A shell edit that failed before changing anything, recovered by later successful work.
///
/// The Bridge never reruns a historical mutation and never matches only on an identical command. It accepts this conclusion
/// only when all of the following hold, each read from retained evidence:
/// * the command is a plain `&&` chain whose FIRST step is a `sed -i` that the sed parser rejected, with no output other than
///   that parser error, so no later step of the chain ran and nothing was edited;
/// * every edit in the chain is a simple substitution or line append, whose intended text is present in the file's final content;
/// * a later successful event modified each target file; and
/// * a later passing check, after that modification, covers each target (analyzer path or test scope).
/// Anything else (another operator, a `;`, a redirect, a pipe, an unverifiable edit) is not recovered, and a current failure is
/// never suppressed. The raw failure stays in the history.
Map<String, Object?>? recoveredEdit(ReviewEvent failed, List<ReviewEvent> all, String Function(ReviewEvent) outputOf, List<Map<String, Object?>> checks, String root) {
  final command = failed.target;
  if (failed.tool != 'Bash' || failed.exitCode != 1 || command == null) return null;
  final segments = _andSegments(command);
  if (segments == null || segments.isEmpty || !RegExp(r'^sed\s+-i\b').hasMatch(segments.first)) return null;
  final output = outputOf(failed).replaceFirst(RegExp(r'^Exit code 1\s*'), '').trim();
  final lines = output.split('\n').where((l) => l.trim().isNotEmpty).toList();
  if (lines.isEmpty || lines.any((l) => !RegExp(r'^sed: (\d+|-e expression #\d+, char \d+): ').hasMatch(l))) return null;
  final edits = <({String file, String? intended, String? absent})>[];
  for (final s in segments) {
    final edit = _sedEdit(s);
    if (edit != null) {
      edits.add(edit);
    } else if (s.startsWith('sed -i') || !RegExp(r'^(sed -n|grep|head|tail|wc|ls|cat)\b').hasMatch(s) || RegExp(r'(^|\s)\d?>').hasMatch(s)) {
      return null;
    }
  }
  if (edits.isEmpty) return null;
  final targets = <Map<String, Object?>>[];
  for (final edit in edits) {
    final String path;
    try {
      path = resolveInside(root, edit.file);
    } catch (_) {
      return null;
    }
    final file = File(path);
    if (!file.existsSync()) return null;
    final bytes = file.readAsBytesSync();
    final text = utf8.decode(bytes, allowMalformed: true);
    final intended = edit.intended, absent = edit.absent;
    // A substitution or append is shown by its text being in the final file; a line deletion by no line of the final file
    // containing the deleted text (the whole file, never only the addressed lines, so a repeat elsewhere is refused).
    if (intended != null && !text.contains(intended)) return null;
    if (absent != null && text.split('\n').any((l) => l.contains(absent))) return null;
    final mutation = all.where((x) => x.seq > failed.seq && x.kind == 'tool' && x.status == 'ok' && _writes(x, edit.file)).lastOrNull;
    if (mutation == null) return null;
    final validation = checks.where((c) => c['status'] == 'passed' && (c['seq'] as int) > mutation.seq && _covers(c, edit.file)).firstOrNull;
    if (validation == null) return null;
    targets.add({
      'file': edit.file,
      if (edit.intended != null) 'intended_text_in_final_file': true,
      if (edit.absent != null) 'deleted_text_absent_from_final_file': true,
      'final_sha256': sha256.convert(bytes).toString(),
      'later_modified_by': mutation.id,
      'validated_by': 'ev_${validation['seq']}${validation['step'] == null ? '' : '/${validation['step']}'}',
    });
  }
  return {
    'event_id': targets.map((t) => '${t['validated_by']}').first.split('/').first,
    'classification': 'recovered_edit',
    'failed_event': failed.id,
    'targets': targets,
    'basis':
        'The command failed in its first sed step on a parser error, so no step of the && chain ran and nothing was edited. Each target file was later modified by a successful event, its intended text is in the final file, and a later passing check covers it. The failure stays in the raw history; the command was not rerun.',
  };
}

/// Steps of a `&&` chain, or null when the command uses anything else at the top level.
List<String>? _andSegments(String command) {
  final out = <String>[];
  var current = StringBuffer();
  String? quote;
  for (var i = 0; i < command.length; i++) {
    final c = command[i];
    if (quote != null) {
      current.write(c);
      if (c == '\\' && quote == '"' && i + 1 < command.length) {
        current.write(command[++i]);
      } else if (c == quote) {
        quote = null;
      }
      continue;
    }
    final filter = c == '|' ? RegExp(r'^\|(?!\|)\s*(head|tail|wc)(\s+-\w+)*\s*(?=&&|$)').firstMatch(command.substring(i)) : null;
    if (c == '\'' || c == '"') {
      quote = c;
      current.write(c);
    } else if (c == '&' && i + 1 < command.length && command[i + 1] == '&') {
      out.add(current.toString().trim());
      current = StringBuffer();
      i++;
    } else if (filter != null) {
      // A read-only output filter on the end of a step cannot change anything.
      current.write(filter.group(0));
      i += filter.group(0)!.length - 1;
    } else if (c == ';' || c == '|' || c == '&' || c == '\n' || c == '`' || c == r'$' && i + 1 < command.length && command[i + 1] == '(') {
      return null;
    } else {
      current.write(c);
    }
  }
  out.add(current.toString().trim());
  return out.any((s) => s.isEmpty) ? null : out;
}

/// The file and intended effect of a simple `sed -i` substitution, line append or deletion of lines containing one literal
/// text (`/text/d`, `1{/text/d}`, `1,2{/text/d;}`), else null. A deletion has no text to find afterwards; it is shown by the
/// deleted text being absent from the final file.
({String file, String? intended, String? absent})? _sedEdit(String segment) {
  final m = RegExp(r'''^sed\s+-i\s*(?:''|"")?\s*(?:'([^']*)'|"((?:[^"\\]|\\.)*)")\s+(\S+)$''', dotAll: true).firstMatch(segment);
  if (m == null) return null;
  final script = (m.group(1) ?? m.group(2)!).replaceAll(r'\"', '"');
  final file = m.group(3)!.replaceAll(RegExp('^[\'"]|[\'"]\$'), '');
  final sub = RegExp(r'^s(.)((?:(?!\1).)*)\1((?:(?!\1).)+)\1[g]?$', dotAll: true).firstMatch(script);
  if (sub != null) return (file: file, intended: sub.group(3)!.replaceAllMapped(RegExp(r'\\(.)'), (x) => x.group(1) == 'n' ? '\n' : x.group(1)!), absent: null);
  final append = RegExp(r'^\d+a\\\n?(.+)$', dotAll: true).firstMatch(script);
  if (append != null && append.group(1)!.trim().isNotEmpty) return (file: file, intended: append.group(1)!.trim(), absent: null);
  final delete = RegExp(r'^(?:\d+(?:,\d+)?)?\s*\{?\s*/\^?([^/\\.*\[\]+?(){}|^$]+)/d;?\s*\}?$').firstMatch(script);
  if (delete != null && delete.group(1)!.trim().isNotEmpty) return (file: file, intended: null, absent: delete.group(1)!);
  return null;
}

bool _writes(ReviewEvent x, String file) {
  final target = x.target ?? '';
  if (x.tool == 'Bash') {
    return x.exitCode == 0 && target.contains(file) && RegExp(r'sed\s+-i|>>?\s*\S*' + RegExp.escape(file) + r'|perl\s+-\w*i|tee\s').hasMatch(target);
  }
  return const {'Edit', 'Write', 'MultiEdit'}.contains(x.tool) && (target == file || target.endsWith('/$file'));
}

bool _covers(Map<String, Object?> c, String file) {
  bool under(String dir) {
    final d = dir.replaceAll(RegExp(r'^\./|/+$'), '');
    return d == file || file.startsWith('$d/');
  }

  final analyzerPaths = ((c['analyzer'] as Map?)?['paths'] as List?)?.map((p) => '$p') ?? const <String>[];
  if (analyzerPaths.any(under)) return true;
  final scope = c['scope'] as Map?;
  final dirs = ((scope?['dirs'] as List?) ?? const []).map((p) => '$p');
  final files = ((scope?['files'] as List?) ?? const []).map((p) => '$p');
  return c['kind'] == 'test' && (dirs.any(under) || files.contains(file));
}
