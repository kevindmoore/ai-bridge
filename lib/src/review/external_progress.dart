import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';

/// Repository progress that happened outside any Bridge execution.
///
/// A project's worktree can move on after its latest finished execution: the
/// owner or another tool commits work, or saves uncommitted changes. This
/// reports that fact and nothing more: it never creates an execution,
/// completion or review, never marks anything accepted or verified, and never
/// edits the review history.
///
/// Two read-only signals, both relative to the latest finished execution:
/// * commits after the commit its own evidence recorded (`git.head_after`);
/// * tracked or untracked (not ignored) files whose modification time is later
///   than the execution's finish time. File times are a heuristic: they show
///   that something was saved afterwards, not who saved it or whether it is
///   complete, and a checkout or tool can touch files without changing them.
///
/// Generic: it reads only the project path, the execution's evidence file and
/// read-only `git`. A project without Git or without recorded evidence is
/// `unknown`, never `current`.
abstract final class ExternalProgress {
  static const listed = 10;

  /// `state`: `current` (nothing newer), `ahead` (newer commits and/or files
  /// saved after the execution), `diverged` (HEAD does not descend from the
  /// execution's final commit), `execution_active` (an execution is running,
  /// so changes may be its own), `unknown` (no anchor, Git or repository).
  static Map<String, Object?> assess({
    required String projectPath,
    required Execution? latestFinished,
    required bool executionActive,
  }) {
    Map<String, Object?> out(
      String state, [
      Map<String, Object?> more = const {},
    ]) => {
      'state': state,
      'verified': false,
      'reviewed': false,
      'newer_than_latest_execution': state == 'ahead' || state == 'diverged',
      'latest_execution_id': latestFinished?.id,
      ...more,
    };
    if (executionActive) return out('execution_active');
    final anchor = _anchor(latestFinished);
    final head = _git(projectPath, ['rev-parse', 'HEAD']);
    if (anchor == null || head == null) return out('unknown');
    final commits = anchor == head
        ? const <String>[]
        : _git(projectPath, ['merge-base', '--is-ancestor', anchor, head]) ==
              null
        ? null
        : (_git(projectPath, [
                    'log',
                    '--format=%h%x09%an%x09%cI%x09%s',
                    '$anchor..$head',
                  ]) ??
                  '')
              .split('\n')
              .where((l) => l.isNotEmpty)
              .toList();
    if (commits == null) {
      return out('diverged', {
        'anchor': _short(anchor),
        'head': _short(head),
        'note':
            'HEAD does not descend from the latest execution\'s final commit; '
            'the history was rewritten or the branch changed.',
      });
    }
    final files = _savedAfter(projectPath, latestFinished!.finishedAt);
    if (commits.isEmpty && files.isEmpty) {
      return out('current', {'anchor': _short(anchor)});
    }
    return out('ahead', {
      'anchor': _short(anchor),
      'head': _short(head),
      'commit_count': commits.length,
      'commits': [
        for (final line in commits.take(listed))
          () {
            final f = line.split('\t');
            return {
              'sha': f[0],
              'author': f.length > 1 ? f[1] : null,
              'at': f.length > 2 ? f[2] : null,
              'subject': f.length > 3 ? f.sublist(3).join('\t') : null,
            };
          }(),
      ],
      'uncommitted_files_saved_after': files.length,
      'uncommitted_files': files.take(listed).toList(),
      'note':
          'Completed outside a Bridge execution. Not independently reviewed and '
          'not verified by the Bridge; the recorded review of the latest '
          'execution is unchanged.',
    });
  }

  static String? _anchor(Execution? e) {
    if (e == null) return null;
    try {
      final file = File(e.evidencePath);
      if (!file.existsSync()) return null;
      final head =
          ((jsonDecode(file.readAsStringSync()) as Map)['git']
              as Map?)?['head_after'];
      return head is String && head.isNotEmpty ? head : null;
    } catch (_) {
      return null;
    }
  }

  /// Changed or untracked (not ignored) files modified after [since].
  static List<String> _savedAfter(String path, DateTime? since) {
    if (since == null) return const [];
    final status = _git(path, ['status', '--porcelain', '-uall'], trim: false);
    if (status == null) return const [];
    final files = <String>[];
    for (final line in status.split('\n')) {
      if (line.length < 4) continue;
      var name = line.substring(3);
      final arrow = name.indexOf(' -> ');
      if (arrow >= 0) name = name.substring(arrow + 4);
      if (name.startsWith('"') && name.endsWith('"') && name.length > 1) {
        name = name.substring(1, name.length - 1);
      }
      try {
        final stat = FileStat.statSync('$path/$name');
        if (stat.type == FileSystemEntityType.file &&
            stat.modified.isAfter(since)) {
          files.add(name);
        }
      } catch (_) {}
    }
    return files..sort();
  }

  static String _short(String sha) =>
      sha.length > 8 ? sha.substring(0, 8) : sha;

  /// Stdout of a read-only git command, or null on any failure.
  static String? _git(String path, List<String> args, {bool trim = true}) {
    try {
      final result = Process.runSync('git', ['-C', path, ...args], environment: {'GIT_OPTIONAL_LOCKS': '0'});
      if (result.exitCode != 0) return null;
      return trim ? '${result.stdout}'.trim() : '${result.stdout}';
    } catch (_) {
      return null;
    }
  }
}
