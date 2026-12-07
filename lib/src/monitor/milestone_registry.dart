import 'dart:convert';
import 'dart:io';

import '../errors.dart';
import '../execution/execution.dart';
import '../security/redact.dart';

/// Evidence a milestone is judged by. Kinds:
/// - `edits`: files changed in the bridge's before/after snapshot
///   ([match]: a path substring);
/// - `check`: verified test or check results ([match]: a command
///   substring; none = any run of its `type`: `test` (default), `validate`
///   (analyzer or format check) or `build`);
/// - `command`: runs of a command ([match], required) and, optionally, a
///   [progress] counter over its output;
/// - `status_file`: the project's status file changed;
/// - `environment`: the host, architecture and workspace the Bridge ran
///   Claude Code in;
/// - `review`: the independent ChatGPT review;
/// - `none`: nothing the bridge can check (the review confirms it).
const evidenceKinds = {
  'edits',
  'check',
  'command',
  'status_file',
  'environment',
  'review',
  'none',
};

const checkTypes = {'test', 'validate', 'build'};

/// Most milestones per execution.
const maxMilestones = 16;

/// Validates and normalizes registered milestones (from ChatGPT's
/// `run_claude_task` or the owner's CLI). Ids are stable: `m<n>`, by
/// position at registration, never recomputed.
List<Map<String, Object?>> normalizeMilestones(Object? raw) {
  if (raw is! List || raw.isEmpty) {
    throw ToolError('milestones must be a non-empty list.');
  }
  if (raw.length > maxMilestones) {
    throw ToolError('At most $maxMilestones milestones.');
  }
  return [for (var i = 0; i < raw.length; i++) _milestone(raw[i], i)];
}

Map<String, Object?> _milestone(Object? m, int i) {
  if (m is! Map || m['title'] is! String || '${m['title']}'.trim().isEmpty) {
    throw ToolError('Milestone ${i + 1} needs a title.');
  }
  final raw = m['evidence'];
  final parts = raw == null
      ? const <Object?>[]
      : raw is List
      ? raw
      : [raw];
  return {
    'id': 'm${i + 1}',
    'title': _clip(redact('${m['title']}'.trim()), 160),
    'evidence': [
      for (final p in parts) _evidence(p, i),
      if (parts.isEmpty) {'kind': 'none'},
    ],
  };
}

Map<String, Object?> _evidence(Object? p, int i) {
  if (p is! Map || !evidenceKinds.contains(p['kind'])) {
    throw ToolError(
      'Milestone ${i + 1}: evidence kind must be one of '
      '${evidenceKinds.join(', ')}.',
    );
  }
  final match = p['match'];
  if (match != null && (match is! String || match.trim().isEmpty)) {
    throw ToolError('Milestone ${i + 1}: match must be a non-empty string.');
  }
  if (p['kind'] == 'command' && match == null) {
    throw ToolError('Milestone ${i + 1}: a command milestone needs match.');
  }
  final type = p['type'];
  if (type != null && (p['kind'] != 'check' || !checkTypes.contains(type))) {
    throw ToolError(
      'Milestone ${i + 1}: type is for check evidence: '
      '${checkTypes.join(', ')}.',
    );
  }
  final progress = p['progress'];
  if (progress != null) {
    if (progress is! Map ||
        progress['root'] is! String ||
        progress['file'] is! String ||
        progress['total'] is! int ||
        (progress['total'] as int) < 1) {
      throw ToolError(
        'Milestone ${i + 1}: progress needs root (a project directory), '
        'file (a JSONL file name) and a positive total.',
      );
    }
  }
  return {
    'kind': p['kind'],
    'match': ?match,
    'type': ?type,
    if (progress is Map)
      'progress': {
        'root': progress['root'],
        'file': progress['file'],
        'total': progress['total'],
        'key': ?progress['key'],
        'group_by': ?progress['group_by'],
      },
  };
}

final _numbered = RegExp(r'^(\d{1,2})[.)]\s+(.+)$');
final _bullet = RegExp(r'^\s*[-*•]\s+(.+)$');
final _validationHeading = RegExp(
  r'^\s*(?:#+\s*)?(?:validation|verification|testing|tests)\b.*:?\s*$',
  caseSensitive: false,
);
final _anyHeading = RegExp(r'^\s*(?:#+\s|\S.*:\s*$)');
final _testFile = RegExp(r'[\w./-]+_test\.dart\b');
final _toolPath = RegExp(r'\b(?:tool|bin|scripts?)/[\w./-]+\.(?:dart|sh|py)\b');

/// An imperative work item: it starts with a change verb ("Remove …",
/// "Implement …"); a constraint that merely mentions one does not count.
final _work = RegExp(
  r'^\W*(?:fix|implement|change|remove|add|update|refactor|correct|recover|'
  r'rewrite|replace|migrate|improve|create)',
  caseSensitive: false,
);

/// Naming the status file is not updating it ("Read STATUS.md first").
final _writes = RegExp(
  r'\b(?:update|keep|record|write|archive|add)\b',
  caseSensitive: false,
);

/// A delivered change named as a noun ("Search improvements").
final _changeNoun = RegExp(
  r'\b(?:improvements?|implementation)\b',
  caseSensitive: false,
);

/// A constraint ("No new incorrect answers"): only the review checks it.
final _constraint = RegExp(
  r'^\W*(?:no|not|never|do not|without|preserve)\b',
  caseSensitive: false,
);

/// Named checks: tests, and analyzer or format checks.
final _testsNamed = RegExp(r'\btests?\b', caseSensitive: false);
final _validateNamed = RegExp(
  r'\b(?:analy[sz]er|analy[sz]e|format(?:ting|ter)?)\b',
  caseSensitive: false,
);

/// Where it ran: the execution host or workspace.
final _environmentNamed = RegExp(
  r'\b(?:hostname|host|workspace|architecture|execution environment)\b',
  caseSensitive: false,
);

/// Milestones read from the assignment's own structure when ChatGPT did
/// not register any: the top-level numbered work items, then the bullets
/// of a validation section, then the status file and the review. Evidence
/// comes from what an item names: a test file → its verified results, a
/// tool or script path → that command, the status file, or work verbs →
/// code changes; anything else stays unverifiable. Nothing here knows any
/// project.
List<Map<String, Object?>> deriveMilestones(String prompt, String? statusFile) {
  final items = <String>[];
  var inValidation = false;
  for (final line in prompt.split('\n')) {
    final n = _numbered.firstMatch(line);
    if (n != null) {
      items.add(n[2]!);
      continue;
    }
    if (_validationHeading.hasMatch(line)) {
      inValidation = true;
      continue;
    }
    final bullet = inValidation ? _bullet.firstMatch(line) : null;
    if (bullet != null) {
      items.add(bullet[1]!);
      continue;
    }
    if (_anyHeading.hasMatch(line) && !line.startsWith(' ')) {
      inValidation = false;
    }
  }
  final status = statusFile?.split('/').last;
  final list = <Map<String, Object?>>[
    for (final text in items.take(maxMilestones - 2))
      {'title': _title(text), 'evidence': _inferred(text, status)},
  ];
  final hasStatus = list.any(
    (m) =>
        (m['evidence'] as List).any((e) => (e as Map)['kind'] == 'status_file'),
  );
  final asksUpdate =
      status != null &&
      prompt
          .split(RegExp(r'(?<=[.!?])\s|\n'))
          .any((s) => s.contains(status) && _writes.hasMatch(s));
  if (!hasStatus && asksUpdate) {
    list.add({
      'title': 'Update $status',
      'evidence': [
        {'kind': 'status_file'},
      ],
    });
  }
  list.add({
    'title': 'Independent ChatGPT review',
    'evidence': [
      {'kind': 'review'},
    ],
  });
  return normalizeMilestones(list);
}

List<Map<String, Object?>> _inferred(String text, String? status) {
  if (_constraint.hasMatch(text)) return const [];
  final test = _testFile.firstMatch(text)?[0];
  final tool = _toolPath.firstMatch(text)?[0];
  final stem = status?.replaceFirst(RegExp(r'\.\w+$'), '');
  // "STATUS concise …" as an acceptance criterion is the status file.
  final statusItem =
      status != null &&
      ((text.contains(status) && _writes.hasMatch(text)) ||
          (stem != null && text.trimLeft().startsWith(stem)));
  final named = test == null && tool == null;
  return [
    if (test != null) {'kind': 'check', 'match': test.split('/').last},
    if (test == null && tool != null) {'kind': 'command', 'match': tool},
    if (named && _testsNamed.hasMatch(text)) {'kind': 'check'},
    if (named && _validateNamed.hasMatch(text))
      {'kind': 'check', 'type': 'validate'},
    if (statusItem) {'kind': 'status_file'},
    if (_environmentNamed.hasMatch(text)) {'kind': 'environment'},
    if (named &&
        !statusItem &&
        (_work.hasMatch(text) || _changeNoun.hasMatch(text)))
      {'kind': 'edits'},
  ];
}

/// The first clause; a short "Label:" prefix keeps the clause after it.
String _title(String text) {
  final clauses = text.split(RegExp(r'(?<=[.:;])\s')).map((c) => c.trim());
  var first = clauses.first;
  if (first.endsWith(':') && first.length < 30 && clauses.length > 1) {
    first = '$first ${clauses.elementAt(1)}';
  }
  return _clip(first.replaceAll(RegExp(r'[.:;]$'), ''), 120);
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

/// The milestones of one execution, in its own directory
/// (`milestones.json`). Written once at launch (or by the owner's
/// `./bridge milestones register` for a run started before), atomically;
/// a replacement keeps the earlier list in `history`. Executions without
/// the file get the derived list in memory only; their directories are
/// never written by a read.
class MilestoneStore {
  static String pathOf(Execution e) => '${e.dir}/milestones.json';

  static Map<String, Object?>? read(Execution e) {
    final f = File(pathOf(e));
    if (!f.existsSync()) return null;
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  /// Registers [milestones] (already normalized) for [e].
  static Map<String, Object?> register(
    Execution e,
    List<Map<String, Object?>> milestones, {
    required String source,
    required String by,
    bool replace = false,
  }) {
    final old = read(e);
    if (old != null && !replace) {
      throw ToolError(
        'Milestones are already registered for ${e.id} (${old['source']}); '
        'pass --replace to replace them.',
      );
    }
    final record = {
      'execution_id': e.id,
      'source': source,
      'registered_by': by,
      'registered_at': DateTime.now().toUtc().toIso8601String(),
      'milestones': milestones,
      if (old != null)
        'history': [
          ...((old['history'] as List?) ?? const []),
          {...old}..remove('history'),
        ],
    };
    final tmp = File('${pathOf(e)}.tmp');
    tmp.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(record));
    tmp.renameSync(pathOf(e));
    return record;
  }

  /// The registered milestones, else the ones derived from the recorded
  /// prompt (not persisted), else null.
  static ({List<Map<String, Object?>> list, String source})? of(
    Execution e,
    String? statusFile,
  ) {
    final r = read(e);
    final prompt = File(e.promptPath);
    List<Map<String, Object?>>? derived() => prompt.existsSync()
        ? deriveMilestones(prompt.readAsStringSync(), statusFile)
        : null;
    if (r != null && r['milestones'] is List) {
      final stored = [
        for (final m in (r['milestones'] as List).whereType<Map>())
          m.cast<String, Object?>(),
      ];
      // A list derived at launch is the assignment's own structure, not a
      // registration: the same items (same ids and titles) get the current
      // evidence rules, never a different list.
      final again = '${r['source']}'.startsWith('derived') ? derived() : null;
      final same =
          again != null &&
          again.length == stored.length &&
          [
            for (var i = 0; i < stored.length; i++)
              again[i]['id'] == stored[i]['id'] &&
                  again[i]['title'] == stored[i]['title'],
          ].every((x) => x);
      return (list: same ? again : stored, source: '${r['source']}');
    }
    final list = derived();
    return list == null ? null : (list: list, source: 'derived');
  }
}
