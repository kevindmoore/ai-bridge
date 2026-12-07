import 'dart:convert';
import 'dart:io';

import '../config.dart';
import 'supervisor_settings.dart';

/// What [switchSupervisor] did.
class SwitchResult {
  SwitchResult({
    required this.project,
    required this.target,
    required this.changed,
    required this.backupPath,
    required this.notes,
    required this.needsRestart,
  });
  final String project;
  final String target;

  /// False when the project already had this supervisor (nothing written).
  final bool changed;
  final String? backupPath;

  /// Plain statements of what applies and when.
  final List<String> notes;

  /// What only a restart applies (empty when everything is live).
  final List<String> needsRestart;
}

/// Switches [projectId] to [target] in the config file at [configPath].
/// The result is validated with the Bridge's own loader (on a temp file next
/// to the config) before it replaces the file, a timestamped backup is
/// written next to it first, and the replacement is an atomic rename that
/// keeps the file mode. An invalid result is refused and nothing changes.
SwitchResult switchSupervisor(
  String configPath,
  String projectId,
  String target, {
  DateTime Function()? clock,
}) {
  if (!supervisorValues.contains(target)) {
    throw ConfigException('Supervisor must be "chatgpt" or "claude".');
  }
  final file = File(configPath);
  final original = file.readAsStringSync();
  final raw = jsonDecode(original) as Map<String, dynamic>;
  if (!(raw['projects'] as List).any((p) => p is Map && p['id'] == projectId)) {
    throw ConfigException('Unknown project "$projectId".');
  }
  final before = explicitSupervisor(raw, projectId);
  final handoffBefore = handoffProjects(raw).contains(projectId);
  final next = switchedConfig(raw, projectId, target);
  final handoffAfter = handoffProjects(next).contains(projectId);
  if (before == target && handoffBefore == handoffAfter) {
    return SwitchResult(
      project: projectId,
      target: target,
      changed: false,
      backupPath: null,
      notes: ['Project "$projectId" is already supervised by $target.'],
      needsRestart: const [],
    );
  }
  final text = '${const JsonEncoder.withIndent('  ').convert(next)}\n';
  final stamp = (clock?.call() ?? DateTime.now().toUtc())
      .toIso8601String()
      .replaceAll(RegExp(r'[-:]'), '')
      .replaceAll(RegExp(r'\.\d+'), '');
  final tmp = File('$configPath.supervisor-check.tmp');
  tmp.writeAsStringSync(text);
  try {
    BridgeConfig.load(tmp.path);
    final problem = supervisorProblem(next);
    if (problem != null) throw ConfigException(problem);
  } on ConfigException {
    tmp.deleteSync();
    rethrow;
  } catch (e) {
    tmp.deleteSync();
    throw ConfigException('The switched config is invalid: $e');
  }
  final backup = '$configPath.bak-supervisor-$stamp';
  file.copySync(backup);
  Process.runSync('chmod', [
    (file.statSync().mode & 0x1ff).toRadixString(8),
    tmp.path,
  ]);
  tmp.renameSync(configPath);

  final addedPrefix =
      target == supervisorClaude &&
      !_prefixes(raw).contains(loopbackRedirectPrefix) &&
      _prefixes(next).contains(loopbackRedirectPrefix);
  final notes = <String>[
    if (target == supervisorClaude) ...[
      'Removed "$projectId" from chatgpt_handoff.projects: the handoff agent '
          'watches the config and stops delivering to ChatGPT live.',
      'ChatGPT event delivery (MCP events, GitHub) for "$projectId" is off '
          'and Claude channel delivery is on; a Bridge running this build '
          're-reads the config at every completion, so this is live.',
    ] else ...[
      'Restored the ChatGPT handoff for "$projectId" and turned Claude '
          'channel delivery off; a Bridge running this build applies it '
          'live at the next completion.',
    ],
  ];
  return SwitchResult(
    project: projectId,
    target: target,
    changed: true,
    backupPath: backup,
    notes: notes,
    needsRestart: [
      if (addedPrefix)
        'The Bridge server: added "$loopbackRedirectPrefix" to '
            'auth.allowed_redirect_prefixes (OAuth redirects are read at '
            'start). Run ./bridge restart when no run is mid-step.',
    ],
  );
}

List<Object?> _prefixes(Map<String, dynamic> raw) =>
    ((raw['auth'] as Map?)?['allowed_redirect_prefixes'] as List?) ?? const [];
