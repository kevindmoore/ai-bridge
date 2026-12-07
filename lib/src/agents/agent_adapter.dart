import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../claude/command.dart';
import '../claude/subscription.dart';
import '../config.dart';
import '../errors.dart';
import '../execution/manager.dart' show childEnvironment;
import '../review/bridge_constants.dart';
import 'agent_settings.dart';

const validEfforts = {'low', 'medium', 'high', 'xhigh', 'max'};
final _safeModelIdPattern = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$');

/// One selectable model for an execution agent, either discovered from the
/// local CLI (`cli_discovered`) or explicitly configured (`configured`).
class AgentModelInfo {
  const AgentModelInfo({
    required this.id,
    required this.label,
    required this.source,
  });

  final String id;
  final String label;
  final String source;

  Map<String, Object?> toJson() => {
    BridgeKeys.id: id,
    'label': label,
    'source': source,
  };
}

/// Capabilities and current readiness of one execution agent adapter.
class AgentCapabilities {
  const AgentCapabilities({
    required this.agent,
    required this.displayName,
    required this.available,
    this.executable,
    this.version,
    required this.unattendedSupported,
    required this.unattendedReason,
    required this.permissionEnforcement,
    required this.supportedPermissionModes,
    required this.supportedEfforts,
    required this.models,
    required this.modelDiscovery,
    required this.reportsActualModel,
    this.defaultModel,
    this.defaultEffort,
    this.authOk,
    this.authReason,
  });

  final String agent;
  final String displayName;
  final bool available;
  final String? executable;
  final String? version;
  final bool unattendedSupported;
  final String unattendedReason;
  final String permissionEnforcement;
  final List<String> supportedPermissionModes;
  final List<String> supportedEfforts;
  final List<AgentModelInfo> models;
  final String modelDiscovery;
  final bool reportsActualModel;
  final String? defaultModel;
  final String? defaultEffort;
  final bool? authOk;
  final String? authReason;

  Map<String, Object?> toJson() => {
    BridgeKeys.agent: agent,
    'display_name': displayName,
    'available': available && unattendedSupported && (authOk ?? true),
    'binary_available': available,
    'executable': executable,
    'version': version,
    'unattended_supported': unattendedSupported,
    'unattended_reason': unattendedReason,
    'permission_enforcement': permissionEnforcement,
    'supported_permission_modes': supportedPermissionModes,
    'supported_efforts': supportedEfforts,
    'models': [for (final m in models) m.toJson()],
    'model_discovery': modelDiscovery,
    'reports_actual_model': reportsActualModel,
    'default_model': defaultModel,
    'default_effort': defaultEffort,
    if (authOk != null) 'auth_ok': authOk,
    if (authReason != null) 'auth_reason': authReason,
  };
}

/// Safe, non-interpolated process invocation prepared by an [AgentAdapter].
class AgentInvocation {
  const AgentInvocation({
    required this.agent,
    required this.executable,
    required this.arguments,
    required this.environment,
    required this.stdinPath,
    required this.requestedModel,
    required this.effort,
    required this.permissionMode,
  });

  final String agent;
  final String executable;
  final List<String> arguments;
  final Map<String, String> environment;
  final String stdinPath;
  final String? requestedModel;
  final String? effort;
  final String permissionMode;
}

/// Boundary between shared Bridge orchestration and a specific CLI agent.
abstract class AgentAdapter {
  String get id;
  String get displayName;
  bool get reportsActualModel;

  int maxDurationMinutes(ProjectConfig project);
  String permissionMode(ProjectConfig project);

  Future<AgentCapabilities> capabilities(
    ProjectConfig project, {
    bool includeAuth = false,
  });

  Future<AuthVerification> preflight(
    ProjectConfig project, {
    String? model,
    String? effort,
  });

  Future<void> validateSelection(
    ProjectConfig project, {
    String? model,
    String? effort,
  });

  AgentInvocation buildInvocation(
    ProjectConfig project, {
    required String executionId,
    required String prompt,
    required String promptPath,
    required String stateDir,
    String? resumeSessionId,
    String? testTool,
    bool autonomous = false,
    Map<String, Object?>? continuation,
    int? timeLimitMinutes,
    String? model,
    String? effort,
  });
}

/// Resolves an agent executable against PATH and standard macOS locations.
String resolveAgentExecutable(String name, {required String agent}) {
  if (name.contains('/')) {
    final file = File(expandHome(name));
    if (file.existsSync()) return file.path;
    throw ToolError(
      'Configured $agent executable does not exist: $name.',
    );
  }
  final home = Platform.environment['HOME'] ?? '';
  final dirs = [
    ...(Platform.environment['PATH'] ?? '').split(':'),
    '$home/.local/bin',
    '/opt/homebrew/bin',
    '/usr/local/bin',
    if (agent == AgentIds.agy) '/Applications/Gemini.app/Contents/Helpers',
  ];
  for (final d in dirs) {
    if (d.isEmpty) continue;
    final f = File('$d/$name');
    if (f.existsSync()) return f.path;
  }
  throw ToolError(
    'Cannot find "$name" on PATH for agent "$agent". Set $agent.executable in '
    'the bridge config to its absolute path.',
  );
}

void _validateModelAndEffortSyntax({
  required String agent,
  String? model,
  String? effort,
  List<String> allowedModels = const [],
}) {
  if (model != null && model.trim().isNotEmpty) {
    final trimmed = model.trim();
    if (!_safeModelIdPattern.hasMatch(trimmed) || trimmed.startsWith('-')) {
      throw ToolError(
        'Invalid model identifier "$model" for agent "$agent".',
      );
    }
    if (allowedModels.isNotEmpty && !allowedModels.contains(trimmed)) {
      throw ToolError(
        'Model "$trimmed" is not available for agent "$agent". Available '
        'models: ${allowedModels.join(', ')}.',
      );
    }
  }
  if (effort != null && effort.trim().isNotEmpty) {
    if (!validEfforts.contains(effort.trim())) {
      throw ToolError(
        'Effort "$effort" is not supported by agent "$agent". Supported '
        'efforts: ${validEfforts.join(', ')}.',
      );
    }
  }
}

/// Adapter for Claude Code (`claude`), preserving existing Bridge behavior.
class ClaudeAgentAdapter implements AgentAdapter {
  ClaudeAgentAdapter();

  final Map<String, (AuthVerification, DateTime)> _authCache = {};
  final Map<String, (String?, DateTime)> _versionCache = {};

  @override
  String get id => AgentIds.claude;

  @override
  String get displayName => 'Claude Code';

  @override
  bool get reportsActualModel => true;

  @override
  int maxDurationMinutes(ProjectConfig project) =>
      project.claude.maxDurationMinutes;

  @override
  String permissionMode(ProjectConfig project) => project.claude.permissionMode;

  List<AgentModelInfo> _configuredModels(ProjectConfig project) {
    final seen = <String>{};
    final out = <AgentModelInfo>[];
    for (final m in [
      ...project.claude.configuredModels,
      if (project.claude.model != null) project.claude.model!,
    ]) {
      final trimmed = m.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(
          AgentModelInfo(
            id: trimmed,
            label: trimmed,
            source: 'configured',
          ),
        );
      }
    }
    return out;
  }

  Future<String?> _discoverVersion(String exe, Map<String, String> env) async {
    final cached = _versionCache[exe];
    if (cached != null &&
        DateTime.now().difference(cached.$2) < const Duration(seconds: 60)) {
      return cached.$1;
    }
    try {
      final r = await Process.run(
        exe,
        ['--version'],
        environment: env,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 10));
      if (r.exitCode == 0) {
        final v = (r.stdout as String).trim().split('\n').first.trim();
        _versionCache[exe] = (v, DateTime.now());
        return v;
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<AgentCapabilities> capabilities(
    ProjectConfig project, {
    bool includeAuth = false,
  }) async {
    final models = _configuredModels(project);
    final unattendedOk = allowedPermissionModes.contains(
      project.claude.permissionMode,
    );
    String? exe;
    try {
      exe = resolveAgentExecutable(project.claude.executable, agent: id);
    } on ToolError catch (e) {
      return AgentCapabilities(
        agent: id,
        displayName: displayName,
        available: false,
        unattendedSupported: false,
        unattendedReason: e.message,
        permissionEnforcement:
            '--permission-mode ${project.claude.permissionMode} --permission-prompts none --settings <deny+sandbox>',
        supportedPermissionModes: allowedPermissionModes.toList(),
        supportedEfforts: validEfforts.toList(),
        models: models,
        modelDiscovery: 'configured_only',
        reportsActualModel: true,
        defaultModel: project.claude.model,
        defaultEffort: project.claude.effort,
      );
    }
    final env = childEnvironment('caps', remove: project.claude.removeEnv);
    final version = await _discoverVersion(exe, env);
    AuthVerification? auth;
    if (includeAuth) {
      auth = await preflight(project);
    }
    return AgentCapabilities(
      agent: id,
      displayName: displayName,
      available: true,
      executable: exe,
      version: version,
      unattendedSupported: unattendedOk,
      unattendedReason: unattendedOk
          ? 'Enforces ${project.claude.permissionMode} with --permission-prompts none and explicit tool/path deny rules.'
          : 'Permission mode "${project.claude.permissionMode}" is not allowed for unattended runs.',
      permissionEnforcement:
          '--permission-mode ${project.claude.permissionMode} --permission-prompts none --settings <deny+sandbox>',
      supportedPermissionModes: allowedPermissionModes.toList(),
      supportedEfforts: validEfforts.toList(),
      models: models,
      modelDiscovery: 'configured_only',
      reportsActualModel: true,
      defaultModel: project.claude.model,
      defaultEffort: project.claude.effort,
      authOk: auth?.ok,
      authReason: auth?.reason,
    );
  }

  @override
  Future<void> validateSelection(
    ProjectConfig project, {
    String? model,
    String? effort,
  }) async {
    if (!allowedPermissionModes.contains(project.claude.permissionMode)) {
      throw ToolError(
        'Claude Code permission_mode "${project.claude.permissionMode}" is not '
        'supported for unattended execution.',
      );
    }
    _validateModelAndEffortSyntax(
      agent: id,
      model: model ?? project.claude.model,
      effort: effort ?? project.claude.effort,
      allowedModels: project.claude.configuredModels,
    );
  }

  @override
  Future<AuthVerification> preflight(
    ProjectConfig project, {
    String? model,
    String? effort,
  }) async {
    try {
      await validateSelection(project, model: model, effort: effort);
      final exe = resolveAgentExecutable(project.claude.executable, agent: id);
      final cached = _authCache[exe];
      if (cached != null &&
          cached.$1.ok &&
          DateTime.now().difference(cached.$2) < const Duration(seconds: 60)) {
        return cached.$1;
      }
      final env = childEnvironment(
        'preflight',
        remove: project.claude.removeEnv,
      );
      final v = await verifySubscription(
        executable: exe,
        environment: env,
        workingDirectory: project.path,
      );
      _authCache[exe] = (v, DateTime.now());
      return v;
    } on ToolError catch (e) {
      return AuthVerification(ok: false, reason: e.message);
    }
  }

  @override
  AgentInvocation buildInvocation(
    ProjectConfig project, {
    required String executionId,
    required String prompt,
    required String promptPath,
    required String stateDir,
    String? resumeSessionId,
    String? testTool,
    bool autonomous = false,
    Map<String, Object?>? continuation,
    int? timeLimitMinutes,
    String? model,
    String? effort,
  }) {
    final resolvedModel = model ?? project.claude.model;
    final resolvedEffort = effort ?? project.claude.effort;
    _validateModelAndEffortSyntax(
      agent: id,
      model: resolvedModel,
      effort: resolvedEffort,
      allowedModels: project.claude.configuredModels,
    );
    final exe = resolveAgentExecutable(project.claude.executable, agent: id);
    final args = buildClaudeArgs(
      project,
      executionId: executionId,
      resumeSessionId: resumeSessionId,
      testTool: testTool,
      autonomous: autonomous,
      continuation: continuation,
      timeLimitMinutes: timeLimitMinutes,
      modelOverride: resolvedModel,
      effortOverride: resolvedEffort,
    );
    final env = childEnvironment(
      executionId,
      remove: project.claude.removeEnv,
      extra: {
        'CLAUDE_BRIDGE_STATE_DIR': stateDir,
        'CLAUDE_BRIDGE_PROJECT_ID': project.id,
        if (project.testReuseInputs.isNotEmpty)
          'CLAUDE_BRIDGE_TEST_INPUTS': project.testReuseInputs.join(':'),
      },
    );
    return AgentInvocation(
      agent: id,
      executable: exe,
      arguments: args,
      environment: env,
      stdinPath: promptPath,
      requestedModel: resolvedModel,
      effort: resolvedEffort,
      permissionMode: project.claude.permissionMode,
    );
  }
}

/// Result status of querying AGY models via `agy models`.
enum AgyDiscoveryStatus {
  ok,
  unauthenticated,
  timedOut,
  discoveryFailed,
  parseFailed,
  noModels,
}

/// Detailed result of querying AGY models, distinguishing authentication,
/// timeout, CLI failure, parsing, and successful discovery.
class AgyModelDiscoveryResult {
  const AgyModelDiscoveryResult({
    required this.status,
    this.models = const [],
    this.error,
    this.exitCode,
  });

  final AgyDiscoveryStatus status;
  final List<AgentModelInfo> models;
  final String? error;
  final int? exitCode;
}

/// Adapter for Antigravity CLI (`agy`), using verified local CLI flags and
/// sandboxed permission enforcement.
class AgyAgentAdapter implements AgentAdapter {
  AgyAgentAdapter();

  final Map<String, (AgyModelDiscoveryResult, DateTime)> _modelsCache = {};
  final Map<String, (String?, DateTime)> _versionCache = {};

  @override
  String get id => AgentIds.agy;

  @override
  String get displayName => 'Antigravity (AGY)';

  /// `agy --output-format stream-json` does not include the active model name
  /// in its `init` or `result` events, so the Bridge always records
  /// `reported_model: "unverified"` rather than claiming the requested model
  /// was independently confirmed by the CLI stream.
  @override
  bool get reportsActualModel => false;

  @override
  int maxDurationMinutes(ProjectConfig project) =>
      project.agy.maxDurationMinutes;

  @override
  String permissionMode(ProjectConfig project) => project.agy.permissionMode;

  Future<String?> _discoverVersion(String exe, Map<String, String> env) async {
    final cached = _versionCache[exe];
    if (cached != null &&
        DateTime.now().difference(cached.$2) < const Duration(seconds: 60)) {
      return cached.$1;
    }
    try {
      final r = await Process.run(
        exe,
        ['--version'],
        environment: env,
        includeParentEnvironment: false,
      ).timeout(const Duration(seconds: 10));
      if (r.exitCode == 0) {
        final v = (r.stdout as String).trim().split('\n').first.trim();
        _versionCache[exe] = (v, DateTime.now());
        return v;
      }
    } catch (_) {}
    return null;
  }

  static final _modelLinePattern = RegExp(
    r'^([A-Za-z0-9][A-Za-z0-9._:-]*)(?:[\t\s]+(.*))?$',
  );

  static final _ignoredDiscoveryPrefixes = const [
    'fetching',
    'usage',
    'error',
    'warning',
    'flags',
    'list available',
  ];

  static bool _isAuthError(String text) {
    final lower = text.toLowerCase();
    return lower.contains('sign in') ||
        lower.contains('sign-in') ||
        lower.contains('signed in') ||
        lower.contains('logged in') ||
        lower.contains('unauthenticated') ||
        lower.contains('authentication') ||
        lower.contains('login') ||
        lower.contains('not authorized');
  }

  /// Parses `agy models` stdout lines. Supports both tab-separated
  /// (`model-id\tDisplay Label (Effort)`), space-separated, and parenthesized
  /// formats (`model-id (Display Label)`).
  static List<AgentModelInfo> parseModelsOutput(String stdout) {
    final out = <AgentModelInfo>[];
    final seen = <String>{};
    for (final raw in stdout.split('\n')) {
      final line = raw.trim().replaceFirst(RegExp(r'^[-*]\s+'), '');
      if (line.isEmpty || line.contains('...')) continue;
      final lineLower = line.toLowerCase();
      if (_ignoredDiscoveryPrefixes.any((p) => lineLower.startsWith(p))) {
        continue;
      }
      final m = _modelLinePattern.firstMatch(line);
      if (m == null) continue;
      final id = m.group(1)!.trim();
      var label = m.group(2)?.trim();
      if (label != null && label.startsWith('(') && label.endsWith(')')) {
        label = label.substring(1, label.length - 1).trim();
      }
      if (label == null || label.isEmpty) {
        label = id;
      }
      if (seen.add(id)) {
        out.add(
          AgentModelInfo(id: id, label: label, source: 'cli_discovered'),
        );
      }
    }
    return out;
  }

  List<AgentModelInfo> cachedModels(ProjectConfig project) {
    final seen = <String>{};
    final out = <AgentModelInfo>[];
    for (final entry in _modelsCache.values) {
      for (final m in entry.$1.models) {
        if (seen.add(m.id)) out.add(m);
      }
    }
    for (final cfg in [
      ...project.agy.configuredModels,
      if (project.agy.model != null) project.agy.model!,
    ]) {
      final trimmed = cfg.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        out.add(
          AgentModelInfo(id: trimmed, label: trimmed, source: 'configured'),
        );
      }
    }
    return out;
  }

  Future<AgyModelDiscoveryResult> _discoverModelsResult(
    String exe,
    ProjectConfig project,
    Map<String, String> env,
  ) async {
    final cached = _modelsCache[exe];
    if (cached != null &&
        DateTime.now().difference(cached.$2) < const Duration(seconds: 60)) {
      return cached.$1;
    }

    AgyModelDiscoveryResult result;
    try {
      final r = await Process.run(
        exe,
        ['models'],
        environment: env,
        includeParentEnvironment: false,
        workingDirectory: project.path,
      ).timeout(const Duration(seconds: 15));

      final stdoutStr = (r.stdout as String?) ?? '';
      final stderrStr = (r.stderr as String?) ?? '';
      final combinedErr = '$stderrStr\n$stdoutStr'.trim();

      if (r.exitCode != 0) {
        if (_isAuthError(combinedErr)) {
          final firstLine = combinedErr.isNotEmpty
              ? combinedErr.split('\n').first
              : 'Please sign in to view available models.';
          result = AgyModelDiscoveryResult(
            status: AgyDiscoveryStatus.unauthenticated,
            error: firstLine,
            exitCode: r.exitCode,
          );
        } else {
          result = AgyModelDiscoveryResult(
            status: AgyDiscoveryStatus.discoveryFailed,
            error: combinedErr.isNotEmpty
                ? combinedErr.split('\n').first
                : 'Process exited with code ${r.exitCode}',
            exitCode: r.exitCode,
          );
        }
      } else {
        final models = parseModelsOutput(stdoutStr);
        if (models.isNotEmpty) {
          result = AgyModelDiscoveryResult(
            status: AgyDiscoveryStatus.ok,
            models: models,
            exitCode: 0,
          );
          _modelsCache[exe] = (result, DateTime.now());
        } else if (stdoutStr.trim().isNotEmpty) {
          result = AgyModelDiscoveryResult(
            status: AgyDiscoveryStatus.parseFailed,
            error: 'Output could not be parsed: "${stdoutStr.trim().split('\n').first}"',
            exitCode: 0,
          );
        } else {
          result = const AgyModelDiscoveryResult(
            status: AgyDiscoveryStatus.noModels,
            exitCode: 0,
          );
        }
      }
    } on TimeoutException {
      result = const AgyModelDiscoveryResult(
        status: AgyDiscoveryStatus.timedOut,
        error: 'Process timed out after 15 seconds',
      );
    } catch (e) {
      result = AgyModelDiscoveryResult(
        status: AgyDiscoveryStatus.discoveryFailed,
        error: e.toString(),
      );
    }

    return result;
  }

  Future<List<AgentModelInfo>> _discoverModels(
    String exe,
    ProjectConfig project,
    Map<String, String> env,
  ) async {
    final discovery = await _discoverModelsResult(exe, project, env);
    final seen = {for (final m in discovery.models) m.id};
    final combined = [...discovery.models];
    for (final cfg in [
      ...project.agy.configuredModels,
      if (project.agy.model != null) project.agy.model!,
    ]) {
      final trimmed = cfg.trim();
      if (trimmed.isNotEmpty && seen.add(trimmed)) {
        combined.add(
          AgentModelInfo(
            id: trimmed,
            label: trimmed,
            source: 'configured',
          ),
        );
      }
    }
    return combined;
  }

  /// Checks whether `~/.gemini/antigravity-cli/settings.json` forces paid
  /// Gemini Developer API key billing (`modelProvider: "gemini"`).
  String? _paidProviderViolation() {
    final home = Platform.environment['HOME'];
    if (home == null) return null;
    final f = File('$home/.gemini/antigravity-cli/settings.json');
    if (!f.existsSync()) return null;
    try {
      final raw = jsonDecode(f.readAsStringSync());
      if (raw is Map && raw['modelProvider'] == 'gemini') {
        return 'AGY settings.json sets modelProvider="gemini" (paid API key mode).';
      }
    } catch (_) {}
    return null;
  }

  @override
  Future<AgentCapabilities> capabilities(
    ProjectConfig project, {
    bool includeAuth = false,
  }) async {
    final modeOk = allowedAgyPermissionModes.contains(
      project.agy.permissionMode,
    );
    final paidViolation = _paidProviderViolation();
    String? exe;
    try {
      exe = resolveAgentExecutable(project.agy.executable, agent: id);
    } on ToolError catch (e) {
      return AgentCapabilities(
        agent: id,
        displayName: displayName,
        available: false,
        unattendedSupported: false,
        unattendedReason: e.message,
        permissionEnforcement:
            '--mode ${project.agy.permissionMode} --sandbox --settings <proceed-in-sandbox+deny>',
        supportedPermissionModes: allowedAgyPermissionModes.toList(),
        supportedEfforts: validEfforts.toList(),
        models: [
          for (final m in project.agy.configuredModels)
            AgentModelInfo(id: m, label: m, source: 'configured'),
        ],
        modelDiscovery: 'cli_models_command',
        reportsActualModel: false,
        defaultModel: project.agy.model,
        defaultEffort: project.agy.effort,
      );
    }
    final env = childEnvironment('caps', remove: project.agy.removeEnv);
    final version = await _discoverVersion(exe, env);
    final models = await _discoverModels(exe, project, env);
    final unattendedOk = modeOk && paidViolation == null;
    final unattendedReason = !modeOk
        ? 'Permission mode "${project.agy.permissionMode}" cannot enforce unattended safety gates. Use one of: ${allowedAgyPermissionModes.join(', ')}.'
        : (paidViolation ??
              'Enforces --sandbox with toolPermission="${project.agy.permissionMode == 'plan' ? 'strict' : 'proceed-in-sandbox'}", allowNonWorkspaceAccess=false, and explicit command deny rules.');
    AuthVerification? auth;
    if (includeAuth) {
      auth = await preflight(project);
    }
    return AgentCapabilities(
      agent: id,
      displayName: displayName,
      available: true,
      executable: exe,
      version: version,
      unattendedSupported: unattendedOk,
      unattendedReason: unattendedReason,
      permissionEnforcement:
          '--mode ${project.agy.permissionMode} --sandbox --settings <proceed-in-sandbox+deny>',
      supportedPermissionModes: allowedAgyPermissionModes.toList(),
      supportedEfforts: validEfforts.toList(),
      models: models,
      modelDiscovery: models.any((m) => m.source == 'cli_discovered')
          ? 'cli_models_command'
          : 'configured_only',
      reportsActualModel: false,
      defaultModel: project.agy.model,
      defaultEffort: project.agy.effort,
      authOk: auth?.ok,
      authReason: auth?.reason,
    );
  }

  @override
  Future<void> validateSelection(
    ProjectConfig project, {
    String? model,
    String? effort,
  }) async {
    if (!allowedAgyPermissionModes.contains(project.agy.permissionMode)) {
      throw ToolError(
        'AGY permission_mode "${project.agy.permissionMode}" cannot enforce '
        'unattended safety gates. Allowed modes: '
        '${allowedAgyPermissionModes.join(', ')}.',
      );
    }
    final paid = _paidProviderViolation();
    if (paid != null) {
      throw ToolError('Refusing AGY launch: $paid');
    }
    final exe = resolveAgentExecutable(project.agy.executable, agent: id);
    final env = childEnvironment('validate', remove: project.agy.removeEnv);
    final models = await _discoverModels(exe, project, env);
    _validateModelAndEffortSyntax(
      agent: id,
      model: model ?? project.agy.model,
      effort: effort ?? project.agy.effort,
      allowedModels: [for (final m in models) m.id],
    );
  }

  @override
  Future<AuthVerification> preflight(
    ProjectConfig project, {
    String? model,
    String? effort,
  }) async {
    try {
      await validateSelection(project, model: model, effort: effort);
      final exe = resolveAgentExecutable(project.agy.executable, agent: id);
      final env = childEnvironment('preflight', remove: project.agy.removeEnv);
      final version = await _discoverVersion(exe, env);
      if (version == null || version.isEmpty) {
        return AuthVerification(
          ok: false,
          reason: '`agy --version` did not return a valid version.',
          provider: 'agy',
        );
      }
      final discovery = await _discoverModelsResult(exe, project, env);
      switch (discovery.status) {
        case AgyDiscoveryStatus.ok:
          return AuthVerification(
            ok: true,
            reason:
                'AGY ($version) local account verified (${discovery.models.length} models available), no paid API key in use',
            method: 'antigravity-local',
            subscription: 'antigravity',
            apiKeySource: 'none',
            provider: 'firstParty',
          );
        case AgyDiscoveryStatus.unauthenticated:
          return AuthVerification(
            ok: false,
            reason:
                'AGY is not signed in. Run `agy` in an interactive terminal to sign in (${discovery.error}).',
            provider: 'agy',
          );
        case AgyDiscoveryStatus.timedOut:
          return AuthVerification(
            ok: false,
            reason: 'AGY model discovery timed out: ${discovery.error}.',
            provider: 'agy',
          );
        case AgyDiscoveryStatus.discoveryFailed:
          return AuthVerification(
            ok: false,
            reason: 'AGY model discovery failed: ${discovery.error}.',
            provider: 'agy',
          );
        case AgyDiscoveryStatus.parseFailed:
          return AuthVerification(
            ok: false,
            reason:
                'AGY model discovery output could not be parsed: ${discovery.error}.',
            provider: 'agy',
          );
        case AgyDiscoveryStatus.noModels:
          return AuthVerification(
            ok: false,
            reason: 'AGY returned no available models (`agy models`).',
            provider: 'agy',
          );
      }
    } on ToolError catch (e) {
      return AuthVerification(ok: false, reason: e.message, provider: 'agy');
    } catch (e) {
      return AuthVerification(
        ok: false,
        reason: 'Could not verify AGY readiness: $e',
        provider: 'agy',
      );
    }
  }

  /// Normalizes a deny entry into AGY's `command(<prefix>)` syntax (without `*`
  /// globs, which AGY's token regex rejects).
  static String normalizeDenyRule(String rule) {
    final trimmed = rule.trim();
    final bashMatch = RegExp(r'^Bash\((.+)\)$').firstMatch(trimmed);
    if (bashMatch != null) {
      var inner = bashMatch.group(1)!.trim();
      inner = inner.replaceAll(RegExp(r'[:\s]*\*+$'), '').trim();
      if (inner.isNotEmpty && !inner.contains('*')) {
        return 'command($inner)';
      }
    }
    final cmdMatch = RegExp(r'^command\((.+)\)$').firstMatch(trimmed);
    if (cmdMatch != null) {
      final inner = cmdMatch
          .group(1)!
          .trim()
          .replaceAll(RegExp(r'[:\s]*\*+$'), '')
          .trim();
      if (inner.isNotEmpty) return 'command($inner)';
    }
    return trimmed;
  }

  @override
  AgentInvocation buildInvocation(
    ProjectConfig project, {
    required String executionId,
    required String prompt,
    required String promptPath,
    required String stateDir,
    String? resumeSessionId,
    String? testTool,
    bool autonomous = false,
    Map<String, Object?>? continuation,
    int? timeLimitMinutes,
    String? model,
    String? effort,
  }) {
    final a = project.agy;
    if (!allowedAgyPermissionModes.contains(a.permissionMode)) {
      throw StateError(
        'Refusing AGY permission mode ${a.permissionMode} for unattended execution.',
      );
    }
    final paid = _paidProviderViolation();
    if (paid != null) {
      throw StateError('Refusing AGY launch: $paid');
    }
    final resolvedModel = model ?? a.model;
    final resolvedEffort = effort ?? a.effort;
    _validateModelAndEffortSyntax(
      agent: id,
      model: resolvedModel,
      effort: resolvedEffort,
      allowedModels: a.configuredModels,
    );
    final exe = resolveAgentExecutable(a.executable, agent: id);
    final extraDenied =
        (continuation?['excluded_denied_commands'] as List?) ?? const [];
    final denyRules = <String>{
      for (final r in a.disallowedTools) normalizeDenyRule(r),
      for (final r in extraDenied)
        if (r is String && r.trim().isNotEmpty)
          normalizeDenyRule('command(${r.trim()})'),
    }.toList();
    final allowRules = <String>{
      if (a.filesystemReadPaths != null)
        for (final path in a.filesystemReadPaths!) 'read_file($path)',
      if (a.filesystemWritePaths != null)
        for (final path in a.filesystemWritePaths!) ...[
          'read_file($path)',
          'write_file($path)',
        ],
      if (a.allowedDomains != null)
        for (final domain in a.allowedDomains!) 'read_url($domain)',
    }.toList();
    final settings = <String, Object?>{
      'toolPermission': a.permissionMode == 'plan'
          ? 'strict'
          : 'proceed-in-sandbox',
      'enableTerminalSandbox': true,
      'allowNonWorkspaceAccess': false,
      'permissions': {
        if (allowRules.isNotEmpty) 'allow': allowRules,
        'deny': denyRules,
      },
    };
    final systemPrompt = buildBridgeSystemPrompt(
      project,
      filesystemReadPaths: a.filesystemReadPaths,
      filesystemWritePaths: a.filesystemWritePaths,
      allowedDomains: a.allowedDomains,
      testTool: testTool,
      autonomous: autonomous,
      continuation: continuation,
      timeLimitMinutes: timeLimitMinutes,
    );
    final fullPrompt =
        '<bridge_system_instructions>\n'
        '$systemPrompt\n'
        '</bridge_system_instructions>\n\n'
        '$prompt';
    final cliMode = a.permissionMode == 'plan' ? 'plan' : 'accept-edits';
    // Do NOT pass `--add-dir` for `filesystemReadPaths`: in `accept-edits`
    // mode, AGY's `PermissionGrantsFor` grants `write_file(<dir>)` to every
    // `--add-dir` workspace directory. Instead, `read_file(<path>)` in
    // `permissions.allow` mounts `filesystemReadPaths` read-only in `exebox`
    // (`allowedReadPaths`) while `write_file(<path>)` mounts only
    // `filesystemWritePaths` read-write (`allowedWritePaths`).
    final args = <String>[
      '--output-format',
      'stream-json',
      '--mode',
      cliMode,
      '--sandbox',
      '--settings',
      jsonEncode(settings),
      if (resolvedModel != null && resolvedModel.trim().isNotEmpty) ...[
        '--model',
        resolvedModel.trim(),
      ],
      if (resolvedEffort != null && resolvedEffort.trim().isNotEmpty) ...[
        '--effort',
        resolvedEffort.trim(),
      ],
      if (resumeSessionId != null && resumeSessionId.trim().isNotEmpty) ...[
        '--conversation',
        resumeSessionId.trim(),
      ],
      '-p',
      fullPrompt,
    ];
    final env = childEnvironment(
      executionId,
      remove: a.removeEnv,
      extra: {
        'CLAUDE_BRIDGE_STATE_DIR': stateDir,
        'CLAUDE_BRIDGE_PROJECT_ID': project.id,
        if (project.testReuseInputs.isNotEmpty)
          'CLAUDE_BRIDGE_TEST_INPUTS': project.testReuseInputs.join(':'),
      },
    );
    return AgentInvocation(
      agent: id,
      executable: exe,
      arguments: args,
      environment: env,
      stdinPath: '/dev/null',
      requestedModel: resolvedModel,
      effort: resolvedEffort,
      permissionMode: a.permissionMode,
    );
  }
}

/// Resolved agent, model, and effort configuration for an assignment or
/// project default.
class ResolvedAgentConfig {
  const ResolvedAgentConfig({
    required this.agent,
    required this.model,
    required this.effort,
  });

  final String agent;
  final String? model;
  final String? effort;

  Map<String, Object?> toJson() => {
    BridgeKeys.agent: agent,
    BridgeKeys.model: model,
    BridgeKeys.effort: effort,
  };
}

/// Registry of supported [AgentAdapter]s (`claude`, `agy`, and test fakes).
///
/// Never silently falls back to another adapter when a requested agent or
/// model is unavailable.
class AgentRegistry {
  AgentRegistry({
    required this.stateDir,
    Map<String, AgentAdapter>? adapters,
  }) : settings = AgentSettingsStore(stateDir),
       _adapters =
           adapters ??
           {
             AgentIds.claude: ClaudeAgentAdapter(),
             AgentIds.agy: AgyAgentAdapter(),
           };

  final String stateDir;
  final AgentSettingsStore settings;
  final Map<String, AgentAdapter> _adapters;

  Iterable<String> get registeredIds => _adapters.keys;

  AgentAdapter adapterFor(String? agentId) {
    final normalized = (agentId ?? AgentIds.claude).trim().toLowerCase();
    final adapter = _adapters[normalized];
    if (adapter == null) {
      throw ToolError(
        'Agent "$normalized" is not available. Supported execution agents: '
        '${_adapters.keys.join(', ')}.',
      );
    }
    return adapter;
  }

  void register(AgentAdapter adapter) {
    _adapters[adapter.id] = adapter;
  }

  /// Resolves the effective `(agent, model, effort)` for [project] given
  /// optional per-assignment overrides. If an override switches agents away
  /// from the project default without specifying a model/effort, the target
  /// agent's own project configuration is used rather than carrying over a
  /// model ID belonging to the other agent.
  ResolvedAgentConfig resolve(
    ProjectConfig project, {
    String? agentOverride,
    String? modelOverride,
    String? effortOverride,
  }) {
    final defaults = settings.read(project);
    final targetAgent =
        (agentOverride != null && agentOverride.trim().isNotEmpty)
        ? agentOverride.trim().toLowerCase()
        : defaults.agent;
    adapterFor(targetAgent); // Fail closed on unsupported agent ID.
    final sameAgentAsDefault = targetAgent == defaults.agent;
    final fallbackModel = sameAgentAsDefault
        ? defaults.model
        : (targetAgent == AgentIds.agy
              ? project.agy.model
              : project.claude.model);
    final fallbackEffort = sameAgentAsDefault
        ? defaults.effort
        : (targetAgent == AgentIds.agy
              ? project.agy.effort
              : project.claude.effort);
    final resolvedModel =
        (modelOverride != null && modelOverride.trim().isNotEmpty)
        ? modelOverride.trim()
        : fallbackModel;
    final resolvedEffort =
        (effortOverride != null && effortOverride.trim().isNotEmpty)
        ? effortOverride.trim()
        : fallbackEffort;
    return ResolvedAgentConfig(
      agent: targetAgent,
      model: resolvedModel,
      effort: resolvedEffort,
    );
  }

  Future<Map<String, Object?>> describeProject(
    ProjectConfig project, {
    bool includeAuth = false,
  }) async {
    final defaults = settings.read(project);
    final agents = <Map<String, Object?>>[];
    for (final adapter in _adapters.values) {
      final caps = await adapter.capabilities(
        project,
        includeAuth: includeAuth,
      );
      agents.add(caps.toJson());
    }
    return {
      'project': project.id,
      BridgeKeys.agentDefaults: defaults.toJson(),
      BridgeKeys.availableAgents: agents,
    };
  }

  /// Synchronous summary of registered adapters and their configured/cached
  /// models for non-blocking Monitor overview snapshots.
  List<Map<String, Object?>> describeOptionsSync(ProjectConfig project) {
    final out = <Map<String, Object?>>[];
    for (final adapter in _adapters.values) {
      final models = <AgentModelInfo>[];
      if (adapter is ClaudeAgentAdapter) {
        models.addAll(adapter._configuredModels(project));
      } else if (adapter is AgyAgentAdapter) {
        models.addAll(adapter.cachedModels(project));
      }
      out.add({
        BridgeKeys.agent: adapter.id,
        'display_name': adapter.displayName,
        'reports_actual_model': adapter.reportsActualModel,
        'supported_efforts': validEfforts.toList(),
        'default_model': adapter.id == AgentIds.agy
            ? project.agy.model
            : project.claude.model,
        'default_effort': adapter.id == AgentIds.agy
            ? project.agy.effort
            : project.claude.effort,
        'models': [for (final m in models) m.toJson()],
      });
    }
    return out;
  }
}
