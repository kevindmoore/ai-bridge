import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../review/bridge_constants.dart';
import '../state_lock.dart';

/// Project-level default execution agent, model, and effort.
class ProjectAgentDefaults {
  const ProjectAgentDefaults({
    required this.agent,
    this.model,
    this.effort,
    this.updatedAt,
    this.updatedBy,
    this.source = 'project_config',
  });

  final String agent;
  final String? model;
  final String? effort;
  final String? updatedAt;
  final String? updatedBy;
  final String source;

  Map<String, Object?> toJson() => {
    BridgeKeys.agent: agent,
    BridgeKeys.model: model,
    BridgeKeys.effort: effort,
    'source': source,
    if (updatedAt != null) 'updated_at': updatedAt,
    if (updatedBy != null) 'updated_by': updatedBy,
  };

  static ProjectAgentDefaults fromProjectConfig(ProjectConfig project) {
    final defaultAgent = project.defaultAgent;
    if (defaultAgent == AgentIds.agy) {
      return ProjectAgentDefaults(
        agent: AgentIds.agy,
        model: project.agy.model,
        effort: project.agy.effort,
      );
    }
    return ProjectAgentDefaults(
      agent: AgentIds.claude,
      model: project.claude.model,
      effort: project.claude.effort,
    );
  }
}

/// Durable store for project-level agent and model defaults in
/// `${stateDir}/agent_settings/<projectId>.json`.
///
/// Existing projects default to `claude` until explicitly switched.
class AgentSettingsStore {
  AgentSettingsStore(this.stateDir);

  final String stateDir;
  final _changes = StreamController<String>.broadcast();

  Stream<String> get changes => _changes.stream;

  String _filePath(String projectId) => '$stateDir/agent_settings/$projectId.json';

  ProjectAgentDefaults read(ProjectConfig project) {
    final file = File(_filePath(project.id));
    if (!file.existsSync()) {
      return ProjectAgentDefaults.fromProjectConfig(project);
    }
    try {
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is! Map) {
        return ProjectAgentDefaults.fromProjectConfig(project);
      }
      final agent = raw[BridgeKeys.agent] as String? ?? project.defaultAgent;
      final hasModel = raw.containsKey(BridgeKeys.model);
      final hasEffort = raw.containsKey(BridgeKeys.effort);
      final fallbackModel = agent == AgentIds.agy
          ? project.agy.model
          : project.claude.model;
      final fallbackEffort = agent == AgentIds.agy
          ? project.agy.effort
          : project.claude.effort;
      return ProjectAgentDefaults(
        agent: agent,
        model: hasModel ? raw[BridgeKeys.model] as String? : fallbackModel,
        effort: hasEffort ? raw[BridgeKeys.effort] as String? : fallbackEffort,
        updatedAt: raw['updated_at'] as String?,
        updatedBy: raw['updated_by'] as String?,
        source: 'saved_override',
      );
    } catch (_) {
      return ProjectAgentDefaults.fromProjectConfig(project);
    }
  }

  ProjectAgentDefaults write(
    ProjectConfig project, {
    required String agent,
    String? model,
    String? effort,
    required String by,
  }) {
    final path = _filePath(project.id);
    Directory('$stateDir/agent_settings').createSync(recursive: true);
    return StateLock.run('$path.lock', () {
      final now = DateTime.now().toUtc().toIso8601String();
      final normalizedModel =
          model == null || model.trim().isEmpty ? null : model.trim();
      final normalizedEffort =
          effort == null || effort.trim().isEmpty ? null : effort.trim();
      final payload = <String, Object?>{
        BridgeKeys.agent: agent,
        BridgeKeys.model: normalizedModel,
        BridgeKeys.effort: normalizedEffort,
        'updated_at': now,
        'updated_by': by,
      };
      final tmp = File('$path.tmp');
      tmp.writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert(payload),
        flush: true,
      );
      tmp.renameSync(path);
      final saved = ProjectAgentDefaults(
        agent: agent,
        model: normalizedModel,
        effort: normalizedEffort,
        updatedAt: now,
        updatedBy: by,
        source: 'saved_override',
      );
      _changes.add(project.id);
      return saved;
    });
  }
}
