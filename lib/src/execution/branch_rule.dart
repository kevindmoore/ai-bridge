import 'dart:io';

import '../config.dart';
import 'execution.dart';

/// A project's branch rule, end to end (2026-11-24).
///
/// A project with a branch policy (`branch` / `allowed_branches` in its configuration) runs only on an allowed branch.
/// The rule is stated to the executor in every run's system prompt (the recorded assignment text is never changed),
/// the branch and HEAD are recorded at launch, and when a run ends the Bridge returns the checkout to the allowed
/// branch when that is safe (never reset, stash or discard). When it is not safe the run is recorded as
/// `finished_on_wrong_branch`, and the next run stays held, visibly, until the owner switches back. Projects without
/// a branch policy are untouched.

/// The branch the Bridge returns a checkout to: the branch the run launched on when the policy allows it, else the
/// configured `branch`, else the first exact (non-wildcard) allowed branch. Null when none is known.
String? allowedTarget(ProjectConfig p, {String? launchBranch}) {
  if (!p.hasBranchPolicy) return null;
  if (launchBranch != null && launchBranch.isNotEmpty && p.branchViolation(launchBranch) == null) return launchBranch;
  if (p.branch != null) return p.branch;
  for (final b in p.allowedBranches) {
    if (!b.endsWith('*')) return b;
  }
  return null;
}

/// The plain instruction every executor of [p] receives (null without a branch policy).
String? branchRuleNote(ProjectConfig p) {
  final target = allowedTarget(p);
  if (target == null) return null;
  return 'Branch rule (set by the project owner, enforced by the Bridge). Work and commit on $target. Do not create, '
      'switch to or leave a different branch. If the assignment asks for a branch, still stay on $target: the '
      "owner's rule wins over the request wording.";
}

final _asksForBranch = RegExp(
  r'(git\s+(checkout\s+-b|switch\s+(-c|--create)|branch\s+[A-Za-z0-9])|'
  r'\b(new|local|feature|separate|own|another|different|topic|working)\s+branch\b|'
  r'\bbranch\s+(named|called)\b|'
  r'\b(create|make|open|start|cut)\s+(a\s+|the\s+|an?\s+new\s+)?branch\b|'
  r'\b(work|commit)\s+(in|on)\s+(a|its|their|your)\s+branch\b)',
  caseSensitive: false,
);

/// Whether an assignment's text asks the executor to use a branch of its own.
bool requestAsksForBranch(String text) => _asksForBranch.hasMatch(text);

/// What a launch preview says about the branch rule for [p] and [assignment] (null without a branch policy).
Map<String, Object?>? branchRulePreview(ProjectConfig p, String assignment) {
  final target = allowedTarget(p);
  if (target == null) return null;
  final asks = requestAsksForBranch(assignment);
  return {
    'configured_branch': target,
    'request_asks_for_branch': asks,
    'note': asks
        ? 'The request text asks for a branch. The executor is still told to work and commit on $target: the '
              "project's branch rule wins over the request wording."
        : 'The executor is told to work and commit on $target and not to create or switch branches.',
  };
}

Future<({int code, String out, String err})> _git(String dir, List<String> args) async {
  final r = await Process.run('git', args, workingDirectory: dir);
  return (code: r.exitCode, out: '${r.stdout}', err: '${r.stderr}'.trim());
}

List<String> _nulSplit(String s) => [for (final x in s.split('\x00')) if (x.isNotEmpty) x];

/// The checkout's branch and HEAD now (branch `HEAD` when detached; nulls outside a repository).
Future<({String? branch, String? head})> checkoutState(String dir) async {
  final b = await _git(dir, ['rev-parse', '--abbrev-ref', 'HEAD']);
  final h = await _git(dir, ['rev-parse', 'HEAD']);
  return (branch: b.code == 0 ? b.out.trim() : null, head: h.code == 0 ? h.out.trim() : null);
}

/// The exact command the owner runs to put [p]'s checkout back on its allowed branch.
String switchCommand(ProjectConfig p, String target) => "git -C '${p.path}' switch $target";

/// After a run of [p] ends: leaves the checkout alone when it is on an allowed branch; otherwise switches it back to
/// the allowed branch when that touches no uncommitted file, and reports what happened. Never resets, stashes,
/// discards or forces; the run's commits stay on the branch it made. Null without a branch policy.
Future<Map<String, Object?>?> returnToAllowedBranch(ProjectConfig p, Execution e) async {
  if (!p.hasBranchPolicy) return null;
  final now = await checkoutState(p.path);
  final launch = e.launchGit?['branch'] as String?;
  final target = allowedTarget(p, launchBranch: launch);
  final base = <String, Object?>{
    'checked_at': DateTime.now().toUtc().toIso8601String(),
    'allowed_branch': target,
    'launch_branch': launch,
    'launch_head': e.launchGit?['head'] ?? e.beforeHead,
    'found_branch': now.branch,
    'found_head': now.head,
  };
  if (now.branch != null && p.branchViolation(now.branch) == null) {
    return {...base, 'state': 'on_allowed_branch'};
  }
  int? commits;
  final from = (e.launchGit?['head'] ?? e.beforeHead) as String?;
  if (from != null && now.head != null) {
    final c = await _git(p.path, ['rev-list', '--count', '$from..${now.head}']);
    if (c.code == 0) commits = int.tryParse(c.out.trim());
  }
  final made = {
    'run_branch': now.branch,
    'run_commit': now.head,
    'commits_since_launch': commits,
  };
  Map<String, Object?> wrong(String why) => {
    ...base,
    ...made,
    'state': 'finished_on_wrong_branch',
    'reason': why,
    'next_actor': 'owner',
    'action': target == null
        ? 'Switch ${p.path} to an allowed branch (${[?p.branch, ...p.allowedBranches].join(', ')}).'
        : 'Run: ${switchCommand(p, target)}',
    if (target != null) 'action_command': switchCommand(p, target),
    'note': 'Nothing was reset, stashed or discarded. The next run stays held until the checkout is on '
        '${target ?? 'an allowed branch'}; it then starts by itself.',
  };
  if (target == null) return wrong('No allowed branch with an exact name is configured to switch back to.');
  if (now.branch == null || now.head == null) return wrong('The checkout\'s branch could not be read.');
  if (now.branch == 'HEAD') {
    return wrong('The checkout is on a detached HEAD; switching away could leave its commits on no branch.');
  }
  final exists = await _git(p.path, ['rev-parse', '--verify', '--quiet', 'refs/heads/$target']);
  if (exists.code != 0) return wrong('The allowed branch $target does not exist locally.');
  // Files the switch would rewrite, against every uncommitted or untracked file in the checkout.
  final differ = await _git(p.path, ['diff', '--name-only', '-z', 'refs/heads/$target', now.head!]);
  final dirty = await _git(p.path, ['status', '--porcelain=v1', '-z', '--untracked-files=all']);
  if (differ.code != 0 || dirty.code != 0) {
    return wrong('The Bridge could not compare the branches safely: ${differ.err} ${dirty.err}'.trim());
  }
  final changed = _nulSplit(differ.out).toSet();
  final uncommitted = <String>{};
  final entries = _nulSplit(dirty.out);
  for (var i = 0; i < entries.length; i++) {
    final x = entries[i];
    if (x.length < 4) continue;
    uncommitted.add(x.substring(3));
    // A rename or copy carries its source path as the next entry.
    if ((x[0] == 'R' || x[0] == 'C') && i + 1 < entries.length) uncommitted.add(entries[++i]);
  }
  final overlap = (changed.intersection(uncommitted).toList()..sort());
  if (overlap.isNotEmpty) {
    return wrong(
      'Switching to $target would touch ${overlap.length} uncommitted file(s): '
      '${overlap.take(8).join(', ')}${overlap.length > 8 ? ', …' : ''}.',
    );
  }
  final sw = await _git(p.path, ['switch', '--no-guess', target]);
  final after = await checkoutState(p.path);
  if (sw.code != 0 || after.branch != target) {
    return wrong('git switch $target did not succeed: ${sw.err.isEmpty ? 'exit ${sw.code}' : sw.err}');
  }
  return {
    ...base,
    ...made,
    'state': 'returned_to_allowed_branch',
    'switched_to': target,
    'note': 'The run ended on ${now.branch}; the Bridge switched the checkout back to $target. Its commits stay on '
        '${now.branch} (${now.head!.substring(0, 12)}); merging them is the owner\'s choice.',
  };
}

/// One state every tool reports for an execution: `held`, `queued`, `running` or `done`, and for a held one its
/// reason, who acts next, what they do, and whether it then starts by itself.
Map<String, Object?> runStatusOf(Execution e, ProjectConfig? p) {
  final state = switch (e.state) {
    ExecutionState.queued => e.heldReason == null ? 'queued' : 'held',
    ExecutionState.running || ExecutionState.finalizing => 'running',
    _ => 'done',
  };
  return {
    'execution_id': e.id,
    'state': state,
    if (state == 'held') ...heldAction(e.heldReason!, p),
  };
}

/// Who must act on a held execution and how, from its recorded reason.
Map<String, Object?> heldAction(String reason, ProjectConfig? p) {
  final target = p == null ? null : allowedTarget(p);
  if (p != null &&
      target != null &&
      (reason.contains('is on branch') || reason.contains('approved proposal branch changed'))) {
    return {
      'held_reason': reason,
      'next_actor': 'owner',
      'next_action': 'Switch the checkout back to $target with the command below. Commits on the other branch are '
          'kept. The held run then starts by itself; no Resume is needed.',
      'action_command': switchCommand(p, target),
      'starts_by_itself': true,
    };
  }
  if (reason.contains(' is PAUSED') || reason.contains(' is STOPPED')) {
    return {
      'held_reason': reason,
      'next_actor': 'owner',
      'next_action': 'Resume automation when you want it to run (Monitor: Automation > Resume).',
      'starts_by_itself': false,
    };
  }
  if (reason.startsWith('The execution workspace changed;')) {
    return {
      'held_reason': reason,
      'next_actor': 'owner',
      'next_action': 'Restore the project\'s original path in the configuration and restart the Bridge.',
      'starts_by_itself': false,
    };
  }
  if (reason.startsWith('Launch outcome is uncertain;')) {
    return {
      'held_reason': reason,
      'next_actor': 'owner',
      'next_action': 'Check whether the original process ran, then cancel this run or start it again deliberately.',
      'starts_by_itself': false,
    };
  }
  if (reason.startsWith('Workspace restored;')) {
    return {'held_reason': reason, 'next_actor': 'the Bridge', 'next_action': 'Nothing; launch checks run now.', 'starts_by_itself': true};
  }
  return {
    'held_reason': reason,
    'next_actor': 'owner',
    'next_action': 'Fix what the reason names. The Bridge re-checks on its own and the held run then starts by itself.',
    'starts_by_itself': true,
  };
}
