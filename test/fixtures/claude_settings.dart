// Writes the Claude Code `--settings` JSON the bridge would pass for one
// project, or the configuration error, to a file. Run it with the HOME under
// test (see test/git_config_sandbox_test.dart): the sandbox paths are derived
// from the process environment.
//
// Usage: dart test/fixtures/claude_settings.dart <config.json> <project> <out>
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/claude/command.dart';

void main(List<String> args) {
  final out = File(args[2]);
  try {
    final project = BridgeConfig.load(args[0]).project(args[1])!;
    final argv = buildClaudeArgs(project, executionId: 'fixture');
    out.writeAsStringSync(argv[argv.indexOf('--settings') + 1]);
  } on ConfigException catch (e) {
    out.writeAsStringSync(jsonEncode({'config_error': e.message}));
  }
}
