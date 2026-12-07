import '../execution/execution.dart';
import '../execution/manager.dart';
import '../projects/git.dart';
import '../security/redact.dart';

/// Minimum time between live working-tree snapshots of a running task.
const liveSnapshotInterval = Duration(seconds: 20);
const _diffLimit = 30000;

class _Cached {
  _Cached(this.at, this.afterTree, this.files, this.live);
  final DateTime at;
  final String afterTree;
  final List<Map<String, Object?>> files;
  final bool live;
}

/// Files changed by one execution, from the bridge's task-scoped git
/// snapshots: the working tree at launch versus now (running) or at
/// completion (finished). Pre-existing uncommitted changes never appear.
class FileChangeTracker {
  FileChangeTracker(this.manager);

  final ExecutionManager manager;
  final Map<String, _Cached> _cache = {};
  final Map<String, Future<_Cached?>> _inflight = {};

  Future<Map<String, Object?>> changes(
    Execution e, {
    bool refresh = false,
  }) async {
    final c = await _get(e, refresh: refresh);
    if (c == null) {
      return {
        'available': false,
        'reason': e.beforeTree == null
            ? 'No launch snapshot (not a git repository, or the task never started).'
            : 'Snapshot not computed yet.',
      };
    }
    int count(String change) =>
        c.files.where((f) => f['change'] == change).length;
    return {
      'available': true,
      'live': c.live,
      'as_of': c.at.toIso8601String(),
      'created': count('created'),
      'modified': count('modified'),
      'deleted': count('deleted'),
      'files': c.files,
      if (c.live)
        'note':
            'Live snapshot of the working tree versus the launch '
            'snapshot; refreshed at most every '
            '${liveSnapshotInterval.inSeconds} s.',
    };
  }

  /// Unified diff of one changed file. [path] must be in the change list,
  /// so this can never read arbitrary repository files.
  Future<Map<String, Object?>> diff(Execution e, String path) async {
    final c = await _get(e);
    if (c == null || !c.files.any((f) => f['path'] == path)) {
      return {'error': 'Not a file changed by this execution.'};
    }
    final project = manager.config.project(e.projectId)!;
    final text = await manager.gitFor(project).diffTrees(
      e.beforeTree!,
      c.afterTree,
      ['--no-color', '--no-renames', '--', path],
    );
    final safe = redact(text);
    return {
      'path': path,
      'complete': safe.length <= _diffLimit,
      'diff': safe.length <= _diffLimit ? safe : safe.substring(0, _diffLimit),
      if (safe.length > _diffLimit)
        'note':
            'Diff is ${safe.length} characters; the first $_diffLimit are shown. '
            'The full task diff is in ${e.diffPath}.',
    };
  }

  /// The launch snapshot, the snapshot it is compared with (live while
  /// running, final afterwards) and the changed files; null when the task
  /// has no snapshots.
  Future<
    ({
      String before,
      String after,
      List<Map<String, Object?>> files,
      bool live,
    })?
  >
  snapshot(Execution e) async {
    final c = await _get(e);
    if (c == null) return null;
    return (
      before: e.beforeTree!,
      after: c.afterTree,
      files: c.files,
      live: c.live,
    );
  }

  Future<_Cached?> _get(Execution e, {bool refresh = false}) {
    final c = _cache[e.id];
    if (c != null) {
      // Final snapshots never change; live ones are throttled.
      if (!c.live) return Future.value(c);
      final maxAge = refresh
          ? const Duration(seconds: 3)
          : liveSnapshotInterval;
      if (isActive(e.state) && DateTime.now().difference(c.at) < maxAge) {
        return Future.value(c);
      }
    }
    // Block body: returning the removed future from the callback would make
    // whenComplete wait on itself forever.
    return _inflight[e.id] ??= _compute(e).whenComplete(() {
      _inflight.remove(e.id);
    });
  }

  Future<_Cached?> _compute(Execution e) async {
    final project = manager.config.project(e.projectId);
    if (project == null || e.beforeTree == null) return null;
    final git = manager.gitFor(project);
    String? after;
    var live = isActive(e.state);
    if (!live) {
      final ev = manager.readEvidence(e);
      after = (ev?['git'] as Map?)?['after_tree'] as String?;
    }
    if (after == null) {
      if (!live) return null;
      after = await git.snapshotTree();
      if (after == null) return null;
    }
    final files = await _files(git, e.beforeTree!, after);
    final c = _Cached(DateTime.now().toUtc(), after, files, live);
    _cache[e.id] = c;
    return c;
  }

  Future<List<Map<String, Object?>>> _files(
    Git git,
    String before,
    String after,
  ) async {
    final status = await git.diffTrees(before, after, [
      '--name-status',
      '--no-renames',
      '-z',
    ]);
    final numstat = await git.diffTrees(before, after, [
      '--numstat',
      '--no-renames',
      '-z',
    ]);
    final counts = <String, (int?, int?)>{};
    for (final rec in numstat.split('\u0000')) {
      final f = rec.split('\t');
      if (f.length < 3) continue;
      counts[f.sublist(2).join('\t')] = (
        int.tryParse(f[0]),
        int.tryParse(f[1]),
      );
    }
    final parts = status.split('\u0000');
    final files = <Map<String, Object?>>[];
    for (var i = 0; i + 1 < parts.length; i += 2) {
      final code = parts[i].trim();
      final path = parts[i + 1];
      if (code.isEmpty) continue;
      final n = counts[path];
      files.add({
        'path': path,
        'change': switch (code[0]) {
          'A' => 'created',
          'D' => 'deleted',
          _ => 'modified',
        },
        // Null for binary files, where git reports no line counts.
        'added': n?.$1,
        'deleted': n?.$2,
      });
    }
    return files;
  }
}
