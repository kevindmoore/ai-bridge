import 'dart:convert';
import 'dart:io';

class GitResult {
  GitResult(this.exitCode, this.stdout, this.stderr);
  final int exitCode;
  final String stdout;
  final String stderr;
  bool get ok => exitCode == 0;
}

/// Read-mostly git access for a project.
///
/// Every command runs with `GIT_OPTIONAL_LOCKS=0` so status checks never
/// rewrite the project's index. Working-tree snapshots are written to the
/// bridge's own object directory (with the project's objects as an
/// alternate), so the project repository itself is never modified.
class Git {
  Git(this.root, {required this.snapshotObjectDir});

  final String root;
  final String snapshotObjectDir;

  Future<GitResult> run(
    List<String> args, {
    Map<String, String>? env,
    Duration timeout = const Duration(seconds: 60),
  }) async {
    final process = await Process.start(
      'git',
      args,
      workingDirectory: root,
      environment: {
        'GIT_OPTIONAL_LOCKS': '0',
        'GIT_TERMINAL_PROMPT': '0',
        'LC_ALL': 'C',
        ...?env,
      },
    );
    final out = process.stdout.transform(utf8.decoder).join();
    final err = process.stderr.transform(utf8.decoder).join();
    final code = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    return GitResult(code, await out, await err);
  }

  Future<bool> isRepository() async =>
      (await run(['rev-parse', '--is-inside-work-tree'])).stdout.trim() ==
      'true';

  /// The checked-out branch name; `HEAD` when detached, null when [root] is
  /// not a repository.
  Future<String?> currentBranch() async {
    final r = await run(['rev-parse', '--abbrev-ref', 'HEAD']);
    return r.exitCode == 0 ? r.stdout.trim() : null;
  }

  Future<Map<String, Object?>> summary({
    int maxFiles = 40,
    int maxCommits = 5,
  }) async {
    if (!await isRepository()) return {'is_git_repository': false};
    final branch = (await run([
      'rev-parse',
      '--abbrev-ref',
      'HEAD',
    ])).stdout.trim();
    final head = (await run(['log', '-1', '--format=%h %cs %s'])).stdout.trim();
    final log = (await run([
      'log',
      '-$maxCommits',
      '--format=%h %cs %s',
    ])).stdout.trim().split('\n').where((l) => l.isNotEmpty).toList();
    final entries = await statusEntries();
    final counts = <String, int>{};
    for (final e in entries) {
      counts[e.code] = (counts[e.code] ?? 0) + 1;
    }
    return {
      'is_git_repository': true,
      'branch': branch,
      'head': head,
      'recent_commits': log,
      'uncommitted_counts': counts,
      'uncommitted_total': entries.length,
      'uncommitted_sample': [
        for (final e in entries.take(maxFiles)) '${e.code} ${e.path}',
      ],
      if (entries.length > maxFiles)
        'uncommitted_sample_note':
            'Showing $maxFiles of ${entries.length} uncommitted paths.',
    };
  }

  Future<List<StatusEntry>> statusEntries() async {
    final r = await run([
      'status',
      '--porcelain=v1',
      '-z',
      '--untracked-files=all',
    ]);
    if (!r.ok) return const [];
    final parts = r.stdout.split('\u0000');
    final entries = <StatusEntry>[];
    for (var i = 0; i < parts.length; i++) {
      final p = parts[i];
      if (p.length < 4) continue;
      final code = p.substring(0, 2).trim();
      entries.add(StatusEntry(code, p.substring(3)));
      // Renames and copies carry the original path as the next field.
      if (p[0] == 'R' || p[0] == 'C') i++;
    }
    return entries;
  }

  String? _objectsDir;

  Future<Map<String, String>> _snapshotEnv() async {
    var objects = _objectsDir;
    if (objects == null) {
      objects = (await run([
        'rev-parse',
        '--git-path',
        'objects',
      ])).stdout.trim();
      if (!objects.startsWith('/')) objects = '$root/$objects';
      _objectsDir = objects;
    }
    return {
      'GIT_OBJECT_DIRECTORY': snapshotObjectDir,
      'GIT_ALTERNATE_OBJECT_DIRECTORIES': objects,
    };
  }

  /// Records the full working tree (tracked + untracked, honouring
  /// .gitignore) as a tree object and returns its id, or null when the
  /// project is not a git repository.
  Future<String?> snapshotTree() async {
    if (!await isRepository()) return null;
    Directory(snapshotObjectDir).createSync(recursive: true);
    final indexPath = (await run([
      'rev-parse',
      '--git-path',
      'index',
    ])).stdout.trim();
    final tempDir = Directory.systemTemp.createTempSync('bridge-index-');
    try {
      final tempIndex = '${tempDir.path}/index';
      final real = File(
        indexPath.startsWith('/') ? indexPath : '$root/$indexPath',
      );
      if (real.existsSync()) real.copySync(tempIndex);
      final env = {...await _snapshotEnv(), 'GIT_INDEX_FILE': tempIndex};
      final add = await run(
        ['add', '-A', '--', '.'],
        env: env,
        timeout: const Duration(minutes: 5),
      );
      if (!add.ok) throw StateError('git add failed: ${add.stderr.trim()}');
      final tree = await run(['write-tree'], env: env);
      if (!tree.ok) {
        throw StateError('git write-tree failed: ${tree.stderr.trim()}');
      }
      return tree.stdout.trim();
    } finally {
      tempDir.deleteSync(recursive: true);
    }
  }

  Future<String> diffTrees(
    String before,
    String after,
    List<String> options,
  ) async {
    final r = await run([
      'diff',
      ...options,
      before,
      after,
    ], env: await _snapshotEnv());
    if (!r.ok) throw StateError('git diff failed: ${r.stderr.trim()}');
    return r.stdout;
  }

  /// Content of [path] in snapshot [tree] (from the bridge's object store),
  /// or null when the file is not in that tree.
  Future<String?> fileAt(String tree, String path) async {
    final r = await run([
      'cat-file',
      'blob',
      '$tree:$path',
    ], env: await _snapshotEnv());
    return r.ok ? r.stdout : null;
  }

  Future<String?> headCommit() async {
    final r = await run(['rev-parse', 'HEAD']);
    return r.ok ? r.stdout.trim() : null;
  }
}

class StatusEntry {
  StatusEntry(this.code, this.path);
  final String code;
  final String path;
}
