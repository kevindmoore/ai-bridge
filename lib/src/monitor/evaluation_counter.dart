import 'dart:convert';
import 'dart:io';

import '../security/paths.dart';

/// Larger output files are not read (the count is then unavailable).
const _maxFileBytes = 64 * 1024 * 1024;
const _maxFiles = 50;
const _cacheFor = Duration(seconds: 15);

/// Live progress of a long evaluation, counted from the rows its harness
/// has already written: every complete JSON line of the named JSONL file
/// under [root] (inside the project) written during this execution. Rows
/// are counted once per [key] (a rerun overwrites, never adds), and
/// grouped by the value at the dotted [group_by] path. Anything that
/// cannot be trusted (a malformed line, an unreadable or oversized file)
/// makes the count unavailable rather than partial. A trailing line still
/// being written is ignored until its newline arrives.
class EvaluationCounter {
  final Map<String, (DateTime, Map<String, Object?>)> _cache = {};

  Map<String, Object?> count({
    required String projectRoot,
    required Map spec,
    required DateTime since,
    DateTime? now,
  }) {
    final at = now ?? DateTime.now().toUtc();
    final cacheKey = '$projectRoot|${jsonEncode(spec)}|$since';
    final hit = _cache[cacheKey];
    if (hit != null && at.difference(hit.$1) < _cacheFor) return hit.$2;
    final result = _count(projectRoot, spec, since);
    _cache[cacheKey] = (at, result);
    return result;
  }

  static Map<String, Object?> _count(String root, Map spec, DateTime since) {
    final total = spec['total'] as int;
    Map<String, Object?> unavailable(String why) => {
      'available': false,
      'total': total,
      'reason': why,
    };
    final String dir;
    try {
      // Canonical, so a project path behind a symlink compares correctly.
      final canonical = Directory(root).resolveSymbolicLinksSync();
      dir = resolveInside(canonical, '${spec['root']}');
    } on PathDeniedException catch (e) {
      return unavailable(e.message);
    } on FileSystemException {
      return unavailable('The project directory is not readable.');
    }
    if (!Directory(dir).existsSync()) {
      return unavailable('No output directory ${spec['root']} yet.');
    }
    final files = <File>[];
    try {
      for (final f in Directory(dir).listSync(recursive: true)) {
        if (f is File &&
            f.uri.pathSegments.last == spec['file'] &&
            !f.lastModifiedSync().toUtc().isBefore(since)) {
          files.add(f);
        }
      }
    } on FileSystemException catch (e) {
      return unavailable('Cannot list the output directory: ${e.message}');
    }
    if (files.isEmpty) {
      return unavailable(
        'No ${spec['file']} written during this execution yet.',
      );
    }
    if (files.length > _maxFiles) {
      return unavailable('Too many ${spec['file']} files to count reliably.');
    }
    files.sort((a, b) => a.path.compareTo(b.path));
    final rows = <String, Object?>{};
    var anonymous = 0;
    for (final f in files) {
      if (f.lengthSync() > _maxFileBytes) {
        return unavailable('${f.path} is too large to count.');
      }
      final text = f.readAsStringSync();
      final complete = text.endsWith('\n')
          ? text
          : text.substring(0, text.lastIndexOf('\n') + 1);
      for (final line in const LineSplitter().convert(complete)) {
        if (line.trim().isEmpty) continue;
        final Object? row;
        try {
          row = jsonDecode(line);
        } on FormatException {
          return unavailable('A malformed line in ${f.path}.');
        }
        if (row is! Map) return unavailable('A non-object row in ${f.path}.');
        final key = spec['key'] == null ? null : _at(row, '${spec['key']}');
        // Only the group value is kept, never the row itself.
        final group = spec['group_by'] == null
            ? null
            : '${_at(row, '${spec['group_by']}') ?? 'unrecorded'}';
        rows[key == null ? '#${anonymous++}' : '${f.parent.path}|$key'] = group;
      }
    }
    final groups = <String, int>{};
    for (final g in rows.values.whereType<String>()) {
      groups[g] = (groups[g] ?? 0) + 1;
    }
    return {
      'available': true,
      'completed': rows.length,
      'total': total,
      if (spec['group_by'] != null) 'group_by': spec['group_by'],
      if (spec['group_by'] != null) 'groups': groups,
      'files': files.length,
      'basis':
          'Complete rows of ${spec['file']} written during this execution '
          '(counted by the bridge from the harness output).',
    };
  }

  static Object? _at(Map row, String path) {
    Object? v = row;
    for (final k in path.split('.')) {
      if (v is! Map) return null;
      v = v[k];
    }
    return v is Map || v is List ? null : v;
  }
}
