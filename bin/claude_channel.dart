import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/config.dart';
import 'package:ai_bridge/src/supervisor/catch_up.dart';
import 'package:ai_bridge/src/supervisor/channel_server.dart';
import 'package:ai_bridge/src/supervisor/supervisor_paths.dart';
import 'package:ai_bridge/src/supervisor/supervisor_settings.dart';

/// The Claude Code channel for one project's supervisor: an MCP server on
/// stdio (spawned by Claude Code from the runtime `.mcp.json`) that listens
/// on 127.0.0.1 for the Bridge's events and pushes them into the session.
///
///     claude_channel --project ID --config PATH_TO_BRIDGE_JSON
///
/// Stdout carries only MCP messages; diagnostics go to stderr.
Future<void> main(List<String> argv) async {
  String? project, configPath;
  for (var i = 0; i < argv.length - 1; i++) {
    if (argv[i] == '--project') project = argv[i + 1];
    if (argv[i] == '--config') configPath = argv[i + 1];
  }
  if (project == null || configPath == null) {
    stderr.writeln('Usage: claude_channel --project <id> --config <bridge.json>');
    exit(64);
  }
  final BridgeConfig config;
  final Map<String, dynamic> raw;
  try {
    config = BridgeConfig.load(configPath);
    raw = jsonDecode(File(configPath).readAsStringSync()) as Map<String, dynamic>;
  } on ConfigException catch (e) {
    stderr.writeln(e.message);
    exit(78);
  }
  if (config.project(project) == null) {
    stderr.writeln('Unknown project "$project".');
    exit(64);
  }
  final dir = supervisorDir(config.stateDir, project);
  if (readChannelSecret(dir) == null) {
    stderr.writeln('No channel secret in $dir; run ./bridge supervise $project.');
    exit(1);
  }
  final server = ChannelServer(
    project: project,
    dir: dir,
    port: channelPort(raw, project),
    input: stdin.transform(utf8.decoder).transform(const LineSplitter()),
    output: stdout,
    catchUp: () => catchUpEvent(config.stateDir, project!),
  );
  try {
    await server.run();
  } on SocketException catch (e) {
    stderr.writeln('Cannot listen on 127.0.0.1:${channelPort(raw, project)}: ${e.message}');
    exit(1);
  }
}
