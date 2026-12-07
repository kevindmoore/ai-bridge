import 'dart:async';
import 'dart:io';

/// Marker placed in the wrapper's argv so a recorded pid can be checked
/// before it is signalled (guards against pid reuse after a restart).
const wrapperMarker = 'ai-bridge-run';

/// The shell wrapper only redirects file descriptors and records the exit
/// status. All arguments arrive as positional parameters, so nothing from the
/// prompt or config is ever interpreted by the shell.
const _wrapperScript = r'''
out="$1"; err="$2"; ec="$3"; in="$4"; shift 4
"$@" < "$in" > "$out" 2> "$err"
status=$?
printf '%s\n' "$status" > "$ec.tmp" && mv "$ec.tmp" "$ec"
''';

class LaunchedProcess {
  LaunchedProcess(this.pid, this.pgid);
  final int pid;
  final int pgid;
}

/// Starts [executable] detached in its own process group with stdin, stdout
/// and stderr bound to files. The process survives a bridge restart and can
/// be re-adopted from the recorded pid and exit-code file.
Future<LaunchedProcess> launchDetached({
  required String executable,
  required List<String> args,
  required String workingDirectory,
  required Map<String, String> environment,
  required String stdinPath,
  required String stdoutPath,
  required String stderrPath,
  required String exitCodePath,
}) async {
  final process = await Process.start(
    '/bin/sh',
    [
      '-c',
      _wrapperScript,
      wrapperMarker,
      stdoutPath,
      stderrPath,
      exitCodePath,
      stdinPath,
      executable,
      ...args,
    ],
    workingDirectory: workingDirectory,
    environment: environment,
    includeParentEnvironment: false,
    mode: ProcessStartMode.detached,
  );
  final pgid = await _pgid(process.pid) ?? process.pid;
  return LaunchedProcess(process.pid, pgid);
}

Future<int?> _pgid(int pid) async {
  final r = await Process.run('ps', ['-o', 'pgid=', '-p', '$pid']);
  return int.tryParse((r.stdout as String).trim());
}

/// True when [pid] is alive and is still a bridge wrapper process.
Future<bool> isWrapperAlive(int pid, {String? executionDir}) async {
  final r = await Process.run('ps', ['-ww', '-o', 'stat=,command=', '-p', '$pid']);
  final line = (r.stdout as String).trim();
  if (r.exitCode != 0 || line.isEmpty || line.startsWith('Z')) return false;
  // Inspect the wrapper's positional file arguments, never the child prompt:
  // a corrective successor legitimately mentions its predecessor there.
  final command = line.replaceFirst(RegExp(r'^\S+\s+'), '');
  // Darwin ps prints embedded newlines as octal escapes; Linux leaves them.
  final script = Platform.isMacOS
      ? _wrapperScript.replaceAll('\n', r'\012') : _wrapperScript;
  final prefix = '/bin/sh -c $script $wrapperMarker ';
  if (!command.startsWith(prefix)) return false;
  if (executionDir == null) return true;
  final streamAndExit =
      '$executionDir/claude_stream.jsonl $executionDir/claude_stderr.log '
      '$executionDir/exit_code ';
  final rest = command.substring(prefix.length);
  return rest.startsWith('$streamAndExit$executionDir/prompt.txt ') ||
      rest.startsWith('$streamAndExit/dev/null ');
}

/// Every live process in group [pgid] or descended from [rootPid].
Future<Set<int>> processTree(int rootPid, int pgid) async {
  final r = await Process.run('ps', ['-A', '-o', 'pid=,ppid=,pgid=']);
  final children = <int, List<int>>{};
  final members = <int>{};
  for (final line in (r.stdout as String).split('\n')) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 3) continue;
    final pid = int.tryParse(f[0]), ppid = int.tryParse(f[1]);
    final group = int.tryParse(f[2]);
    if (pid == null || ppid == null) continue;
    children.putIfAbsent(ppid, () => []).add(pid);
    if (group == pgid) members.add(pid);
  }
  final visited = <int>{};
  final stack = [rootPid];
  while (stack.isNotEmpty) {
    final p = stack.removeLast();
    if (!visited.add(p)) continue;
    stack.addAll(children[p] ?? const []);
  }
  // The root may already have exited; only report processes that exist.
  final all = <int>{...children.values.expand((c) => c)};
  return {...members, ...visited.where(all.contains)};
}

/// Terminates the whole tree: SIGTERM, a grace period, then SIGKILL for any
/// survivor. Returns the pids that were still alive after SIGKILL.
Future<Set<int>> terminateTree(
  int rootPid,
  int pgid, {
  Duration grace = const Duration(seconds: 8),
}) async {
  final initial = await processTree(rootPid, pgid);
  _signalGroup(pgid, 'TERM');
  for (final p in initial) {
    Process.killPid(p, ProcessSignal.sigterm);
  }
  final deadline = DateTime.now().add(grace);
  var alive = initial;
  while (DateTime.now().isBefore(deadline)) {
    await Future<void>.delayed(const Duration(milliseconds: 250));
    alive = await _alive(initial.union(await processTree(rootPid, pgid)));
    if (alive.isEmpty) return {};
  }
  _signalGroup(pgid, 'KILL');
  for (final p in alive) {
    Process.killPid(p, ProcessSignal.sigkill);
  }
  await Future<void>.delayed(const Duration(milliseconds: 300));
  return _alive(alive);
}

void _signalGroup(int pgid, String signal) {
  if (pgid > 1) Process.runSync('kill', ['-$signal', '--', '-$pgid']);
}

Future<Set<int>> _alive(Set<int> pids) async {
  if (pids.isEmpty) return {};
  final r = await Process.run('ps', ['-o', 'pid=,stat=', '-p', pids.join(',')]);
  final alive = <int>{};
  for (final line in (r.stdout as String).split('\n')) {
    final f = line.trim().split(RegExp(r'\s+'));
    if (f.length < 2 || f[1].startsWith('Z')) continue;
    final p = int.tryParse(f[0]);
    if (p != null) alive.add(p);
  }
  return alive;
}
