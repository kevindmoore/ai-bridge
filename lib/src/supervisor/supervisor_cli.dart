import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../execution/manager.dart' show resolveExecutable;
import 'channel_delivery.dart';
import 'channel_server.dart' show channelSecretHeader;
import 'supervisor_paths.dart';
import 'supervisor_runtime.dart';
import 'supervisor_settings.dart';
import 'supervisor_switch.dart';

typedef RunProcess =
    Future<ProcessResult> Function(String exe, List<String> args);

Future<ProcessResult> _run(String exe, List<String> args) =>
    Process.run(exe, args);

const supervisorUsage = '''
  supervisor       Who supervises a project (chatgpt or claude; exactly one):
                     supervisor status
                     supervisor <project> claude|chatgpt
                     supervisor test-event <project> [--wait]
                   claude: leaves the ChatGPT handoff and ChatGPT event
                   delivery, turns on delivery to the Claude channel.
                   chatgpt: restores the ChatGPT handoff exactly.
  supervise        The Claude supervisor session (tmux session
                   bridge-supervisor-<project>, Remote Control on):
                     supervise <project> | supervise <project> --stop''';

/// `./bridge supervisor …` and `./bridge supervise …`. [args] are the
/// positional words after the command (flags in [flags]). Returns the exit
/// code. [repoRoot] is the Bridge checkout (for build/claude_channel).
Future<int> runSupervisorCommand(
  String command,
  List<String> args, {
  required String configPath,
  required String repoRoot,
  Set<String> flags = const {},
  RunProcess run = _run,
  StringSink? out,
  StringSink? err,
  bool interactive = false,
  String? claudeExecutable,
}) async {
  final o = out ?? stdout;
  final e = err ?? stderr;
  Map<String, dynamic> raw() =>
      jsonDecode(File(configPath).readAsStringSync()) as Map<String, dynamic>;
  BridgeConfig config;
  try {
    config = BridgeConfig.load(configPath);
  } on ConfigException catch (x) {
    e.writeln(x.message);
    return 78;
  }

  if (command == 'supervise') {
    if (args.isEmpty) {
      e.writeln('Usage: ./bridge supervise <project> [--stop]');
      return 64;
    }
    return _supervise(
      args.first,
      config,
      raw(),
      configPath,
      repoRoot,
      flags.contains('stop'),
      run,
      o,
      e,
      interactive,
      claudeExecutable,
    );
  }

  if (args.isEmpty) {
    e.writeln(
      'Usage: ./bridge supervisor status | <project> claude|chatgpt | test-event <project>',
    );
    return 64;
  }
  if (args.first == 'status') return _status(config, raw(), run, o);
  if (args.first == 'test-event') {
    if (args.length < 2) {
      e.writeln('Usage: ./bridge supervisor test-event <project> [--wait]');
      return 64;
    }
    return _testEvent(args[1], config, raw(), flags.contains('wait'), o, e);
  }
  if (args.length != 2 || !supervisorValues.contains(args[1])) {
    e.writeln('Usage: ./bridge supervisor <project> claude|chatgpt');
    return 64;
  }
  try {
    final r = switchSupervisor(configPath, args[0], args[1]);
    for (final n in r.notes) {
      o.writeln(n);
    }
    if (r.backupPath != null) o.writeln('Backup: ${r.backupPath}');
    if (r.needsRestart.isNotEmpty) {
      o.writeln('Needs a restart (nothing else does):');
      for (final n in r.needsRestart) {
        o.writeln('  - $n');
      }
    } else if (r.changed) {
      o.writeln('Nothing needs a restart.');
    }
    if (r.changed && args[1] == supervisorClaude) {
      o.writeln('Next: ./bridge supervise ${args[0]}');
    }
    return 0;
  } on ConfigException catch (x) {
    e.writeln('Refused; nothing changed: ${x.message}');
    return 78;
  } on ArgumentError catch (x) {
    e.writeln('Refused; nothing changed: ${x.message}');
    return 64;
  }
}

Future<bool> _tmuxAvailable(RunProcess run) async {
  try {
    final r = await run('which', ['tmux']);
    return r.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

Future<bool> _sessionRunning(RunProcess run, String project) async {
  try {
    final r = await run('tmux', ['has-session', '-t', tmuxSessionName(project)]);
    return r.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

/// Whether the channel listener of [project] answers its gated /health.
Future<String> channelReachability(
  String stateDir,
  Map<String, dynamic> raw,
  String project,
) async {
  final secret = readChannelSecret(supervisorDir(stateDir, project));
  if (secret == null) return 'no channel secret yet';
  final client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 3)
    ..findProxy = ((_) => 'DIRECT');
  try {
    final req = await client
        .getUrl(Uri.parse('http://127.0.0.1:${channelPort(raw, project)}/health'))
        .timeout(const Duration(seconds: 3));
    req.headers.set(channelSecretHeader, secret);
    final res = await req.close().timeout(const Duration(seconds: 3));
    await res.drain<void>();
    return res.statusCode == 200 ? 'reachable' : 'answers HTTP ${res.statusCode}';
  } catch (_) {
    return 'not reachable';
  } finally {
    client.close(force: true);
  }
}

Future<int> _status(
  BridgeConfig config,
  Map<String, dynamic> raw,
  RunProcess run,
  StringSink o,
) async {
  final tmux = await _tmuxAvailable(run);
  for (final p in config.projects) {
    final explicit = explicitSupervisor(raw, p.id);
    final shown = derivedSupervisor(raw, p.id);
    final tag = explicit != null
        ? ''
        : shown == supervisorClaude
        ? ' (derived; not switched: ChatGPT-side delivery unchanged)'
        : ' (derived)';
    o.writeln('${p.id}: supervisor $shown$tag');
    if (explicit == supervisorClaude) {
      final dir = supervisorDir(config.stateDir, p.id);
      final reach = await channelReachability(config.stateDir, raw, p.id);
      final session = !tmux
          ? 'unknown (tmux is not installed)'
          : await _sessionRunning(run, p.id)
          ? 'running (tmux attach -t ${tmuxSessionName(p.id)})'
          : 'not running';
      final r = lastReceipts(dir);
      o.writeln('  channel listener (port ${channelPort(raw, p.id)}): $reach');
      o.writeln('  supervisor session: $session');
      o.writeln(
        '  last event received: ${r.received == null ? 'none' : '${r.received!['event_id']} at ${r.received!['at']}'}',
      );
      o.writeln(
        '  last event acknowledged: ${r.acknowledged == null ? 'none' : '${r.acknowledged!['event_id']} at ${r.acknowledged!['at']}'}',
      );
    }
  }
  return 0;
}

Future<int> _supervise(
  String project,
  BridgeConfig config,
  Map<String, dynamic> raw,
  String configPath,
  String repoRoot,
  bool stop,
  RunProcess run,
  StringSink o,
  StringSink e,
  bool interactive,
  String? claudeExecutable,
) async {
  final p = config.project(project);
  if (p == null) {
    e.writeln('Unknown project "$project".');
    return 64;
  }
  if (!await _tmuxAvailable(run)) {
    e.writeln(
      'tmux is not installed. Install it (brew install tmux) and run this again.',
    );
    return 69;
  }
  final name = tmuxSessionName(project);
  if (stop) {
    if (!await _sessionRunning(run, project)) {
      o.writeln('No supervisor session $name is running.');
      return 0;
    }
    final r = await run('tmux', ['kill-session', '-t', name]);
    if (r.exitCode != 0) {
      e.writeln('Could not stop $name: ${r.stderr}');
      return 1;
    }
    o.writeln('Stopped $name.');
    return 0;
  }
  if (explicitSupervisor(raw, project) != supervisorClaude) {
    e.writeln(
      'Project "$project" is not supervised by Claude. Run ./bridge supervisor $project claude first.',
    );
    return 64;
  }
  final dir = supervisorDir(config.stateDir, project);
  final binary = '$repoRoot/build/claude_channel';
  if (!File(binary).existsSync()) {
    e.writeln('$binary is not built. Run ./bridge help once to build it.');
    return 1;
  }
  writeSupervisorRuntime(
    dir: dir,
    project: project,
    projectPath: p.path,
    bridgePort: config.port,
    channelBinary: binary,
    configPath: configPath,
  );
  if (await _sessionRunning(run, project)) {
    o.writeln('Supervisor session $name is already running.');
    o.writeln('Attach with: tmux attach -t $name   (detach: Ctrl-b d)');
    if (interactive) await _attach(name);
    return 0;
  }
  final claude = claudeExecutable ?? resolveExecutable('claude');
  final cmd = supervisorLaunchCommand(
    claudeExecutable: claude,
    project: project,
    projectPath: p.path,
  );
  final r = await run('tmux', ['new-session', '-d', '-s', name, '-c', dir, cmd]);
  if (r.exitCode != 0) {
    e.writeln('Could not start $name: ${r.stderr}');
    return 1;
  }
  o.writeln('Started $name in $dir.');
  o.writeln(
    'First start must be attended: tmux attach -t $name, accept the development-channel prompt, '
    'authenticate the Bridge MCP with /mcp, then detach with Ctrl-b d.',
  );
  return 0;
}

Future<void> _attach(String name) async {
  final p = await Process.start(
    'tmux',
    ['attach', '-t', name],
    mode: ProcessStartMode.inheritStdio,
  );
  await p.exitCode;
}

Future<int> _testEvent(
  String project,
  BridgeConfig config,
  Map<String, dynamic> raw,
  bool wait,
  StringSink o,
  StringSink e,
) async {
  if (explicitSupervisor(raw, project) != supervisorClaude) {
    e.writeln('Project "$project" is not supervised by Claude.');
    return 64;
  }
  final dir = supervisorDir(config.stateDir, project);
  final secret = readChannelSecret(dir);
  if (secret == null) {
    e.writeln('No channel secret yet. Run ./bridge supervise $project first.');
    return 1;
  }
  final id = 'evt-test-${DateTime.now().toUtc().millisecondsSinceEpoch}';
  final body = {
    'event_id': id,
    'execution_id': 'none',
    'project': project,
    'state': 'test',
    'finished_at': DateTime.now().toUtc().toIso8601String(),
    'review_status': 'not_applicable',
    'test': true,
    'summary_line':
        'Bridge test event for $project. Harmless: call ack_event with this event_id and do nothing else.',
  };
  final res = await sendLocalChannel(
    Uri.parse('http://127.0.0.1:${channelPort(raw, project)}/event'),
    {channelSecretHeader: secret},
    utf8.encode(jsonEncode(body)),
  );
  if (res.status == null || res.status! >= 300) {
    e.writeln(
      'Not delivered: ${res.error ?? 'HTTP ${res.status}'}. Is the supervisor session running (./bridge supervisor status)?',
    );
    return 1;
  }
  o.writeln('Test event $id delivered to the channel.');
  if (!wait) {
    o.writeln('Check ./bridge supervisor status for its acknowledgement.');
    return 0;
  }
  // One bounded wait for this command (not a workflow limit).
  for (var i = 0; i < 60; i++) {
    await Future<void>.delayed(const Duration(seconds: 1));
    if (lastReceipts(dir).acknowledged?['event_id'] == id) {
      o.writeln('Acknowledged by the supervisor.');
      return 0;
    }
  }
  e.writeln('Delivered, but not acknowledged within 60 seconds (the session may be waiting at a prompt).');
  return 1;
}
