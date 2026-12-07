import 'dart:io';

import '../config.dart';

/// Only explicit target metadata is checked. Ordinary prose, examples in code
/// fences and incident labels such as "Project:" are not intent classifiers.
String? assignmentTargetProblem(String assignment, ProjectConfig project) {
  String? pending;
  String? fence;
  for (final raw in assignment.split('\n')) {
    final line = raw.trim().replaceFirst(RegExp(r'\\$'), '').trim();
    final marker = RegExp(r'^(`{3,}|~{3,})').firstMatch(line);
    if (marker != null) {
      final value = marker[1]!;
      if (fence == null) { fence = value; }
      else if (value[0] == fence[0] && value.length >= fence.length) { fence = null; }
      pending = null;
      continue;
    }
    if (fence != null || line.isEmpty) continue;
    final label = RegExp(
      r'^(?:\*\*)?(Project ID|Target project|Target repository|Repository path|Worktree path|Primary(?: [A-Za-z0-9_-]+)* repository)(?:\*\*)?\s*:(?:\*\*)?\s*(.*)$',
      caseSensitive: false,
    ).firstMatch(line);
    String? value;
    if (label != null) { pending = label[1]!.toLowerCase(); value = label[2]!; }
    else if (pending != null && !line.startsWith('#')) { value = line; }
    else { pending = null; }
    if (pending == null || value == null || value.isEmpty) continue;
    value = value.replaceAll('`', '').trim();
    final isProject = pending == 'project id' || pending == 'target project';
    if (isProject && value != project.id && value.toLowerCase() != project.name.toLowerCase()) {
      return 'Assignment target metadata names "$value", but the selected project is "${project.name}" (${project.id}) at ${project.path}. Select the correct project or correct the explicit target metadata. Nothing was launched.';
    }
    if (!isProject && (value.startsWith('/') || value.startsWith('~/'))) {
      final path = expandHome(value);
      var matches = path == project.path;
      if (!matches && pending != 'worktree path') {
        // Repository identity can name the primary checkout while the owner
        // explicitly selected its Codex/Claude worktree. Inspect only selected
        // repository metadata, never traverse the supplied foreign path.
        final listed = Process.runSync('git', ['-C', project.path, 'worktree', 'list', '--porcelain'],
            environment: {'GIT_OPTIONAL_LOCKS': '0'});
        final first = listed.stdout.toString().split('\n').where((s) => s.startsWith('worktree ')).firstOrNull;
        matches = listed.exitCode == 0 && first != null && path == first.substring(9);
      }
      if (!matches) return 'Assignment target metadata names repository "$value", but the selected workspace is ${project.path} (${project.id}). Select the correct registered worktree or correct the target metadata. Nothing was launched.';
    }
    pending = null;
  }
  return null;
}
