import 'dart:convert';
import 'dart:io';

import '../claude/subscription.dart' show isBlockedEnvVar;
import 'supervisor_paths.dart';

/// Single-quotes [s] for a POSIX shell.
String shQuote(String s) => "'${s.replaceAll("'", "'\\''")}'";

String tmuxSessionName(String project) => 'bridge-supervisor-$project';

/// The standing instructions of the supervisor session.
String supervisorClaudeMd(String project) =>
    '''# Bridge supervisor for $project

You are the supervisor for the project `$project`. Claude Code executors do the engineering; you review and launch. You work through the Bridge MCP server (`bridge`) and receive events from `bridge-events`.

## Standing rules

- You review every finished run independently (get_execution_summary, get_review_evidence, and verify claims on disk), record your decision with set_review_status, and launch the next cycle only within what the owner has asked for.
- On each `<channel source="bridge-events">` event: call ack_event with its event_id first, then review and act. Skip a run that is already reviewed. A test event only needs ack_event.
- Contact the owner only with results at milestones, a needed decision (new scope, anything that ships or deletes), or a blocker.
- Never upload, publish, push, or delete files the owner did not name.
- Tell executors to keep scratch files inside their run folder (the Bridge gives each run a scratch folder, TMPDIR); leave no leftovers.
- Do not edit the project yourself. Your edits are limited to this folder.
''';

/// `.mcp.json` of the runtime folder: the Bridge MCP server over HTTP and
/// the channel server over stdio.
Map<String, Object?> supervisorMcpJson({
  required String project,
  required int bridgePort,
  required String channelBinary,
  required String configPath,
}) => {
  'mcpServers': {
    'bridge': {'type': 'http', 'url': 'http://127.0.0.1:$bridgePort/mcp'},
    'bridge-events': {
      'command': channelBinary,
      'args': ['--project', project, '--config', configPath],
    },
  },
};

/// `.claude/settings.json`: the supervisor never stalls on an approval while
/// the owner is away, and cannot change the project.
Map<String, Object?> supervisorSettingsJson({required String projectPath}) => {
  'enableAllProjectMcpServers': true,
  'permissions': {
    // acceptEdits: edits inside this folder need no prompt; the project is
    // denied below, and anything else outside stays unapproved.
    'defaultMode': 'acceptEdits',
    'allow': [
      // Server-level rules approve every tool of that server in every
      // Claude Code version; the wildcard forms are kept for newer ones.
      'mcp__bridge',
      'mcp__bridge-events',
      'mcp__bridge__*',
      'mcp__bridge-events__*',
      'Read',
      'Grep',
      'Glob',
      'Bash(git log *)',
      'Bash(git show *)',
      'Bash(git diff *)',
      'Bash(git status *)',
      'Bash(git status)',
    ],
    'deny': [
      // Edit rules cover every file-writing tool (Write too); a Write rule
      // never matches and Claude Code warns about it.
      'Edit(/${projectPath.startsWith('/') ? projectPath : '/$projectPath'}/**)',
      'Bash(git push *)',
      'Bash(git commit *)',
      'Bash(rm *)',
    ],
  },
};

/// Writes the runtime folder's files (all inside [dir]; nothing else).
void writeSupervisorRuntime({
  required String dir,
  required String project,
  required String projectPath,
  required int bridgePort,
  required String channelBinary,
  required String configPath,
}) {
  Directory('$dir/.claude').createSync(recursive: true);
  File('$dir/CLAUDE.md').writeAsStringSync(supervisorClaudeMd(project));
  const enc = JsonEncoder.withIndent('  ');
  File('$dir/.mcp.json').writeAsStringSync(
    '${enc.convert(supervisorMcpJson(project: project, bridgePort: bridgePort, channelBinary: channelBinary, configPath: configPath))}\n',
  );
  File('$dir/.claude/settings.json').writeAsStringSync(
    '${enc.convert(supervisorSettingsJson(projectPath: projectPath))}\n',
  );
  ensureChannelSecret(dir);
}

/// The shell command tmux runs: Claude Code with Remote Control and the
/// development channel. API-key variables are unset so the session stays on
/// the claude.ai subscription.
String supervisorLaunchCommand({
  required String claudeExecutable,
  required String project,
  required String projectPath,
  Map<String, String>? environment,
}) {
  final blocked = [
    for (final k in (environment ?? Platform.environment).keys)
      if (isBlockedEnvVar(k)) k,
  ]..sort();
  return [
    'env',
    for (final k in blocked) ...['-u', k],
    claudeExecutable,
    '--remote-control',
    'Bridge supervisor $project',
    '--dangerously-load-development-channels',
    'server:bridge-events',
    '--add-dir',
    projectPath,
  ].map(shQuote).join(' ');
}
