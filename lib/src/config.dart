import 'dart:convert';
import 'dart:io';

import 'relay_settings.dart';
import 'supervisor/supervisor_settings.dart';
import 'tunnel_settings.dart';

/// Raised when the bridge configuration is missing or unsafe.
class ConfigException implements Exception {
  ConfigException(this.message);
  final String message;
  @override
  String toString() => 'ConfigException: $message';
}

enum AuthMode { oauth, none }

/// Per-project launch governance. `standard` (the default) keeps every Bridge gate; `simple` launches whenever automation is
/// not paused or stopped, the project has no active task, the concurrency limit allows it, the subscription check passes
/// and the deny list applies (plus the 30-minute identical-repeat check).
enum Governance { standard, simple }

/// Permission modes the bridge will hand to Claude Code. `bypassPermissions`
/// is deliberately absent: the bridge never runs Claude Code unrestricted.
const allowedPermissionModes = {'auto', 'acceptEdits', 'dontAsk', 'plan'};

/// Permission modes the bridge will hand to AGY. `--dangerously-skip-permissions`
/// is deliberately absent: the bridge never runs AGY unrestricted.
const allowedAgyPermissionModes = {'accept-edits', 'auto', 'plan'};

/// Reasoning effort levels supported by Claude Code (`--effort`).
const allowedClaudeEfforts = {'low', 'medium', 'high', 'xhigh', 'max'};

final _validModelNameRe = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._:-]{0,127}$');

/// Tools denied to every bridge-launched Claude Code run unless a project
/// overrides the list. Claude Code's auto mode already blocks production
/// deploys and irreversible deletion; these are an explicit second layer for
/// the operations this workflow must never perform unattended.
const defaultDisallowedTools = [
  'Bash(git push *)',
  'Bash(git reset --hard *)',
  'Bash(git clean *)',
  'Bash(rm -rf *)',
  'Bash(sudo *)',
  'Bash(supabase db push *)',
  'Bash(supabase db reset *)',
  'Bash(supabase functions deploy *)',
  'Bash(supabase secrets *)',
  'Bash(firebase deploy *)',
  'Bash(terraform apply *)',
  'Bash(terraform destroy *)',
];

/// Command prefixes denied to every bridge-launched AGY run unless a project
/// overrides the list. AGY `command(...)` rules match token prefixes without `*`.
const defaultAgyDisallowedTools = [
  'command(git push)',
  'command(git reset --hard)',
  'command(git clean)',
  'command(rm -rf)',
  'command(sudo)',
  'command(supabase db push)',
  'command(supabase db reset)',
  'command(supabase functions deploy)',
  'command(supabase secrets)',
  'command(firebase deploy)',
  'command(terraform apply)',
  'command(terraform destroy)',
];

/// Paths denied even when a project supplies its own tool deny list. This
/// names directories only; it never enumerates or reads their contents.
List<String> protectedPersonalPaths() {
  final home = Platform.environment['HOME'];
  if (home == null) return const [];
  return [for (final rel in const [
    'Desktop', 'Documents', 'Downloads', 'Pictures', 'Photos', 'Movies',
    'Music', 'Library/Mail', 'Library/Messages', 'Library/Photos',
  ]) '$home/$rel'];
}

String _trimTrailingSlashes(String path) =>
    path.length > 1 ? path.replaceFirst(RegExp(r'/+$'), '') : path;

/// Resolves symlinks on the deepest existing ancestor of [path], keeping any
/// not-yet-created suffix segments so symlinked `HOME` or `~/.config` is still
/// matched before `~/.config/git` exists.
String? _resolveDeepestAncestor(String path) {
  final suffix = <String>[];
  var current = _trimTrailingSlashes(path);
  while (current.isNotEmpty) {
    if (FileSystemEntity.typeSync(current, followLinks: false) !=
        FileSystemEntityType.notFound) {
      try {
        final resolved = _trimTrailingSlashes(
          File(current).resolveSymbolicLinksSync(),
        );
        return suffix.isEmpty
            ? resolved
            : '$resolved/${suffix.reversed.join('/')}';
      } on FileSystemException {
        return null;
      }
    }
    final slash = current.lastIndexOf('/');
    if (slash <= 0) return null;
    suffix.add(current.substring(slash + 1));
    current = current.substring(0, slash);
  }
  return null;
}

/// The directories git reads its per-user files from: `$XDG_CONFIG_HOME/git`
/// when that variable is set to an absolute path (per XDG spec), and
/// `~/.config/git`.
List<String> _gitUserDirs(String home, String? xdgConfigHome) {
  final normHome = _trimTrailingSlashes(home);
  final normXdg = xdgConfigHome != null && xdgConfigHome.startsWith('/')
      ? _trimTrailingSlashes(xdgConfigHome)
      : null;
  return {
    if (normXdg != null && normXdg.isNotEmpty) '$normXdg/git',
    '$normHome/.config/git',
  }.toList();
}

/// Git's credential stores (`git credential-store` writes plaintext tokens
/// to them): `~/.git-credentials` and `credentials` under `~/.config/git`
/// (and `$XDG_CONFIG_HOME/git`), plus the same files reached through
/// symlinked directories. Always denied to Claude Code, whether or not they
/// exist.
List<String> gitCredentialPaths({String? home, String? xdgConfigHome}) {
  home ??= Platform.environment['HOME'];
  if (home == null || home.isEmpty) return const [];
  final normHome = _trimTrailingSlashes(home);
  xdgConfigHome ??= Platform.environment['XDG_CONFIG_HOME'];
  final paths = <String>{};
  for (final c in [
    '$normHome/.git-credentials',
    for (final dir in _gitUserDirs(normHome, xdgConfigHome)) '$dir/credentials',
  ]) {
    paths.add(c);
    final ancestorResolved = _resolveDeepestAncestor(c);
    if (ancestorResolved != null) paths.add(ancestorResolved);
    final file = File(c);
    try {
      paths.add(
        '${file.parent.resolveSymbolicLinksSync()}/${file.uri.pathSegments.last}',
      );
      paths.add(file.resolveSymbolicLinksSync());
    } on FileSystemException {
      // The directory or the file does not exist: ancestor resolution above still covers symlinked parents.
    }
  }
  return paths.toList();
}

/// Git's own configuration files, which every git command reads. The sandbox
/// otherwise denies the whole home directory, so even `git status` fails with
/// "unable to access ~/.gitconfig". Only the files git needs are granted
/// (`~/.gitconfig` and `config`, `ignore`, `attributes` under `~/.config/git`
/// or `$XDG_CONFIG_HOME/git`), never their directory: it can also hold the
/// plaintext credential store. Each file is listed only if it exists, with its
/// resolved symlink target (the sandbox checks the resolved path). A dangling
/// link, a non-file, or anything resolving to a credential store is left out.
/// They are granted read-only.
List<String> gitConfigReadPaths({String? home, String? xdgConfigHome}) {
  home ??= Platform.environment['HOME'];
  if (home == null || home.isEmpty) return const [];
  final normHome = _trimTrailingSlashes(home);
  xdgConfigHome ??= Platform.environment['XDG_CONFIG_HOME'];
  final credentials = gitCredentialPaths(
    home: normHome,
    xdgConfigHome: xdgConfigHome,
  ).toSet();
  final paths = <String>{};
  for (final p in [
    '$normHome/.gitconfig',
    for (final dir in _gitUserDirs(normHome, xdgConfigHome))
      for (final name in const ['config', 'ignore', 'attributes']) '$dir/$name',
  ]) {
    if (FileSystemEntity.typeSync(p, followLinks: false) ==
        FileSystemEntityType.notFound) {
      continue;
    }
    final String resolved;
    try {
      resolved = File(p).resolveSymbolicLinksSync();
    } on FileSystemException {
      continue; // A dangling link: git treats it as absent too.
    }
    if (FileSystemEntity.typeSync(resolved) != FileSystemEntityType.file) {
      continue;
    }
    if (credentials.contains(p) || credentials.contains(resolved)) continue;
    paths
      ..add(p)
      ..add(resolved);
  }
  return paths.toList();
}

class ClaudeSettings {
  ClaudeSettings({
    required this.executable,
    required this.permissionMode,
    required this.maxDurationMinutes,
    required this.disallowedTools,
    this.model,
    this.effort,
    this.configuredModels = const [],
    this.maxBudgetUsd,
    this.removeEnv = const [],
    this.filesystemReadPaths,
  });

  final String executable;
  final String permissionMode;
  final int maxDurationMinutes;
  final List<String> disallowedTools;
  final String? model;
  final String? effort;
  final List<String> configuredModels;
  final double? maxBudgetUsd;

  /// Environment variables removed before launching Claude Code, e.g.
  /// ANTHROPIC_API_KEY so it uses the claude.ai subscription login instead.
  final List<String> removeEnv;

  /// Null preserves the installed Claude sandbox policy. An explicit list
  /// enables project-scoped native sandboxing plus these read-only directories.
  final List<String>? filesystemReadPaths;

  static bool isValidModelName(String? model) =>
      model == null ||
      (model.trim().isNotEmpty &&
          _validModelNameRe.hasMatch(model.trim()) &&
          !model.trim().startsWith('-'));

  static ClaudeSettings fromJson(
    Map<String, dynamic> json, {
    ClaudeSettings? fallback,
  }) {
    final mode =
        (json['permission_mode'] as String?) ??
        fallback?.permissionMode ??
        'auto';
    if (!allowedPermissionModes.contains(mode)) {
      throw ConfigException(
        'permission_mode "$mode" is not allowed. Use one of: '
        '${allowedPermissionModes.join(', ')}.',
      );
    }
    final duration =
        (json['max_duration_minutes'] as num?)?.toInt() ??
        fallback?.maxDurationMinutes ??
        90;
    // The runtime limit is the user's setting (no internal ceiling).
    if (duration < 1) {
      throw ConfigException('max_duration_minutes must be at least 1.');
    }
    final canonicalReadPaths = _parseFilesystemReadPaths(
      json,
      fallback?.filesystemReadPaths,
    );
    return ClaudeSettings(
      executable:
          (json['executable'] as String?) ?? fallback?.executable ?? 'claude',
      permissionMode: mode,
      filesystemReadPaths: canonicalReadPaths,
      maxDurationMinutes: duration,
      disallowedTools: [
        ...json.containsKey('disallowed_tools')
            ? List<String>.from(json['disallowed_tools'] as List)
            : (fallback?.disallowedTools ?? defaultDisallowedTools),
        ...List<String>.from(
          (json['extra_disallowed_tools'] as List?) ?? const [],
        ),
      ],
      model: (json['model'] as String?) ?? fallback?.model,
      effort: (json['effort'] as String?) ?? fallback?.effort,
      configuredModels: json.containsKey('models')
          ? List<String>.from(json['models'] as List)
          : (fallback?.configuredModels ?? const []),
      maxBudgetUsd:
          (json['max_budget_usd'] as num?)?.toDouble() ??
          fallback?.maxBudgetUsd,
      removeEnv: json.containsKey('remove_env')
          ? List<String>.from(json['remove_env'] as List)
          : (fallback?.removeEnv ?? const []),
    );
  }
}

class AgySettings {
  AgySettings({
    this.executable = 'agy',
    this.permissionMode = 'accept-edits',
    this.maxDurationMinutes = 90,
    this.disallowedTools = defaultAgyDisallowedTools,
    this.model,
    this.effort,
    this.configuredModels = const [],
    this.removeEnv = const [],
    this.filesystemReadPaths,
    this.filesystemWritePaths,
    this.allowedDomains,
  });

  final String executable;
  final String permissionMode;
  final int maxDurationMinutes;
  final List<String> disallowedTools;
  final String? model;
  final String? effort;
  final List<String> configuredModels;
  final List<String> removeEnv;
  final List<String>? filesystemReadPaths;
  final List<String>? filesystemWritePaths;
  final List<String>? allowedDomains;

  static bool isValidModelName(String? model) =>
      ClaudeSettings.isValidModelName(model);

  static AgySettings fromJson(
    Map<String, dynamic> json, {
    AgySettings? fallback,
    ClaudeSettings? claudeFallback,
  }) {
    final mode =
        (json['permission_mode'] as String?) ??
        fallback?.permissionMode ??
        'accept-edits';
    final duration =
        (json['max_duration_minutes'] as num?)?.toInt() ??
        fallback?.maxDurationMinutes ??
        claudeFallback?.maxDurationMinutes ??
        90;
    if (duration < 1) {
      throw ConfigException('agy.max_duration_minutes must be at least 1.');
    }
    final canonicalReadPaths = _parseFilesystemReadPaths(
      json,
      fallback?.filesystemReadPaths ?? claudeFallback?.filesystemReadPaths,
      allowFiles: true,
    );
    final canonicalWritePaths = _parseFilesystemPaths(
      json,
      key: 'filesystem_write_paths',
      fallback: fallback?.filesystemWritePaths,
      allowFiles: true,
    );
    final parsedAllowedDomains = _parseAllowedDomains(
      json,
      fallback: fallback?.allowedDomains,
    );
    return AgySettings(
      executable:
          (json['executable'] as String?) ?? fallback?.executable ?? 'agy',
      permissionMode: mode,
      filesystemReadPaths: canonicalReadPaths,
      filesystemWritePaths: canonicalWritePaths,
      allowedDomains: parsedAllowedDomains,
      maxDurationMinutes: duration,
      disallowedTools: [
        ...json.containsKey('disallowed_tools')
            ? List<String>.from(json['disallowed_tools'] as List)
            : (fallback?.disallowedTools ?? defaultAgyDisallowedTools),
        ...List<String>.from(
          (json['extra_disallowed_tools'] as List?) ?? const [],
        ),
      ],
      model: (json['model'] as String?) ?? fallback?.model,
      effort: (json['effort'] as String?) ?? fallback?.effort,
      configuredModels: json.containsKey('models')
          ? List<String>.from(json['models'] as List)
          : (fallback?.configuredModels ?? const []),
      removeEnv: json.containsKey('remove_env')
          ? List<String>.from(json['remove_env'] as List)
          : (fallback?.removeEnv ?? const []),
    );
  }
}

List<String>? _parseFilesystemReadPaths(
  Map<String, dynamic> json,
  List<String>? fallback, {
  bool allowFiles = false,
}) => _parseFilesystemPaths(
  json,
  key: 'filesystem_read_paths',
  fallback: fallback,
  allowFiles: allowFiles,
);

List<String>? _parseFilesystemPaths(
  Map<String, dynamic> json, {
  required String key,
  List<String>? fallback,
  bool allowFiles = false,
}) {
  final rawPaths = json.containsKey(key)
      ? List<String>.from(json[key] as List)
      : fallback;
  final canonicalPaths = rawPaths == null ? null : <String>[];
  for (final raw in rawPaths ?? const <String>[]) {
    final expanded = expandHome(raw);
    final dir = Directory(expanded);
    final file = File(expanded);
    final exists = dir.existsSync() || (allowFiles && file.existsSync());
    if (!dir.isAbsolute ||
        raw.split('/').contains('..') ||
        RegExp(r'[?*\[\]\x00]').hasMatch(raw) ||
        !exists) {
      throw ConfigException(
        '$key needs existing absolute ${allowFiles ? 'paths' : 'directories'}: $raw',
      );
    }
    final path = dir.existsSync()
        ? dir.resolveSymbolicLinksSync()
        : file.resolveSymbolicLinksSync();
    final home = Platform.environment['HOME'];
    if (path == '/' ||
        path == home ||
        protectedPersonalPaths().any(
          (p) => path == p || path.startsWith('$p/') || p.startsWith('$path/'),
        )) {
      throw ConfigException(
        '$key cannot grant personal folders or broad ancestor access: $raw',
      );
    }
    // A grant covering git's plaintext credential store would re-allow what
    // the sandbox denies (for example `~/.config` or `~/.config/git`).
    if (gitCredentialPaths().any((p) => path == p || p.startsWith('$path/'))) {
      throw ConfigException(
        '$key cannot grant a directory holding git credentials: $raw',
      );
    }
    canonicalPaths!.add(path);
  }
  return canonicalPaths;
}

final _validDomainPattern = RegExp(
  r'^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?(\.[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?)+$',
);

List<String>? _parseAllowedDomains(
  Map<String, dynamic> json, {
  List<String>? fallback,
}) {
  final rawDomains = json.containsKey('allowed_domains')
      ? List<String>.from(json['allowed_domains'] as List)
      : fallback;
  if (rawDomains == null) return null;
  final normalized = <String>[];
  final seen = <String>{};
  for (final raw in rawDomains) {
    final trimmed = raw.trim().toLowerCase();
    if (trimmed.isEmpty || !_validDomainPattern.hasMatch(trimmed)) {
      throw ConfigException(
        'allowed_domains needs valid hostnames without scheme, path or wildcard: $raw',
      );
    }
    if (seen.add(trimmed)) {
      normalized.add(trimmed);
    }
  }
  return normalized;
}

class ProjectConfig {
  ProjectConfig({
    required this.id,
    required this.name,
    required this.path,
    required this.statusFile,
    required this.instructionFiles,
    required this.contextFiles,
    required this.verifyCommands,
    required this.claude,
    AgySettings? agy,
    this.defaultAgent = 'claude',
    this.testingNotes,
    this.appendSystemPrompt,
    this.testCommandPatterns = const [],
    this.testArtifactRoots = const [],
    this.sourceDocuments = const [],
    this.testBaselineFile,
    this.reviewWatchPaths = const [],
    this.changeAwareTesting = false,
    this.testReuseInputs = const [],
    this.branch,
    this.allowedBranches = const [],
    this.initialAutomationState = 'enabled',
    this.milestoneNoun = 'Milestone',
    this.legacyMilestonePattern,
    this.governance = Governance.standard,
    this.supervisor,
    this.retired = false,
  }) : agy =
           agy ??
           AgySettings(
             maxDurationMinutes: claude.maxDurationMinutes,
             filesystemReadPaths: claude.filesystemReadPaths,
           );

  final String id;
  final String name;
  final String defaultAgent;
  final AgySettings agy;

  /// The Git branch the worktree must be on before any task runs (exact
  /// name); null when the project sets no single expected branch.
  final String? branch;

  /// Further branch names (a trailing `*` matches any suffix) the worktree
  /// may be on. With neither [branch] nor this list set, any branch is fine.
  final List<String> allowedBranches;

  /// Automation state applied once, when the project has no persisted
  /// automation state yet (`enabled`, `paused` or `stopped`). It never
  /// overrides a state the owner already set.
  final String initialAutomationState;

  /// What this project calls a numbered milestone ("Cycle", "Phase", ...).
  final String milestoneNoun;

  /// Optional regex (one capture group) that reads a milestone number out
  /// of the objective of legacy executions recorded without explicit
  /// metadata. Unset: numbers are never inferred.
  final RegExp? legacyMilestonePattern;

  /// Whether a branch policy is configured.
  bool get hasBranchPolicy => branch != null || allowedBranches.isNotEmpty;

  /// Null when [current] satisfies the branch policy, else the reason it
  /// does not. A detached HEAD never satisfies a configured policy.
  String? branchViolation(String? current) {
    if (!hasBranchPolicy) return null;
    final c = current?.trim() ?? '';
    final allowed = [?branch, ...allowedBranches];
    final ok = allowed.any(
      (a) =>
          a.endsWith('*') ? c.startsWith(a.substring(0, a.length - 1)) : c == a,
    );
    if (ok && c.isNotEmpty && c != 'HEAD') return null;
    return 'Project "$id" is on branch '
        '"${c.isEmpty ? 'unknown' : c}", but its configuration allows only: '
        '${allowed.join(', ')}.';
  }

  /// Canonical absolute path of the project root.
  final String path;
  final String statusFile;
  final List<String> instructionFiles;
  final List<String> contextFiles;

  /// Commands the bridge itself runs after a task to produce verified test
  /// evidence. They come only from this file, never from MCP clients.
  final List<List<String>> verifyCommands;
  final ClaudeSettings claude;
  final String? testingNotes;
  final String? appendSystemPrompt;

  /// The explicit `supervisor` (`chatgpt` or `claude`), or null when unset.
  final String? supervisor;

  /// Launch governance (`governance` in the project entry; default standard).
  final Governance governance;

  /// `"retired": true` in the project entry hides the project from the Monitor project list, the owner
  /// approvals and every automation scan. Nothing is deleted: its data stays on disk and removing the flag
  /// (or setting it false) restores it.
  final bool retired;

  /// Extra regexes marking project-specific test commands (e.g. acceptance
  /// scripts) in Claude Code's transcript.
  final List<RegExp> testCommandPatterns;

  /// Directories (absolute, or relative to the project) whose JSON test
  /// reports the dashboard may read. Nothing outside the project is read
  /// unless listed here.
  final List<String> testArtifactRoots;

  /// Project-relative files that are the original source documents of this project's evidence (for example a rule book
  /// PDF). The Bridge only checks and displays whether they are present (existence, size, sha256); it never reads their
  /// meaning, and their presence is not a review of their content.
  final List<String> sourceDocuments;

  /// Optional project file listing known-failing test names (one per line
  /// or a JSON list) for verified baseline comparisons.
  final String? testBaselineFile;

  /// Architecture-sensitive paths the review evidence flags when changed
  /// (labelled regexes over project-relative paths). Evidence only; the
  /// bridge never judges whether a change is acceptable.
  final List<WatchPath> reviewWatchPaths;

  /// Offer Claude Code the `bridge_test` planner/runner (targeted tests and
  /// reuse of verified passes for byte-identical inputs).
  final bool changeAwareTesting;

  /// Extra project-relative files or directories every test depends on
  /// (shared data the tests read through computed paths).
  final List<String> testReuseInputs;
}

class WatchPath {
  WatchPath(this.label, this.pattern);
  final String label;
  final RegExp pattern;
}

class BridgeConfig {
  BridgeConfig({
    required this.host,
    required this.port,
    required this.publicUrl,
    required this.stateDir,
    required this.authMode,
    required this.allowedOrigins,
    required this.allowedRedirectPrefixes,
    required this.tunnel,
    RelaySettings? relay,
    required this.projects,
    required this.maxConcurrentTasks,
    this.workspaceRoot,
    this.monitorAllowStop = false,
    this.monitorAllowLaunch = true,
    this.notifyMacos = false,
    this.chatgptUrl,
    this.keepAwake = true,
    this.resumeRequiresLocal = false,
    this.githubEvents,
    this.chatgptHandoff,
    this.services,
  }) : relay = relay ?? RelaySettings.none();

  final String host;
  final int port;

  /// Public HTTPS origin ChatGPT reaches (tunnel URL), without the /mcp path.
  final String? publicUrl;
  final String stateDir;
  final AuthMode authMode;
  final List<String> allowedOrigins;
  final List<String> allowedRedirectPrefixes;

  /// How ChatGPT reaches the bridge (`tunnel`): quick, named or none.
  final TunnelSettings tunnel;

  /// The fixed-hostname VPS relay (`relay`): SSH reverse tunnel + Caddy.
  final RelaySettings relay;

  /// The tunnel process the bridge runs, or null.
  List<String>? get tunnelCommand => tunnel.command(stateDir);
  final List<ProjectConfig> projects;
  final int maxConcurrentTasks;

  /// Whether the local dashboard may stop a task (always with confirmation).
  final bool monitorAllowStop;

  /// Whether the local dashboard may start a task (`monitor.allow_launch`,
  /// default true). The start still passes every `run_claude_task` gate.
  final bool monitorAllowLaunch;

  /// Opt-in macOS notification when an execution finishes.
  final bool notifyMacos;

  /// The ChatGPT conversation that orchestrates the work. Clicking a
  /// completion notification opens it (with a review prompt on the
  /// clipboard); otherwise the click opens the dashboard.
  final String? chatgptUrl;

  /// Keep the Mac from idle-sleeping while a Claude Code task runs.
  final bool keepAwake;

  /// Resume after a pause or stop only on the Mac (dashboard or CLI), never
  /// through MCP.
  final bool resumeRequiresLocal;

  /// The optional GitHub completion publisher (`github_events`); disabled
  /// unless `enabled` is true.
  final Map<String, dynamic>? githubEvents;

  /// The ChatGPT browser handoff (`chatgpt_handoff`): the conversation to
  /// deliver completion handoffs to. Used only by the separate handoff
  /// agent, and only after the user enables it.
  final Map<String, dynamic>? chatgptHandoff;

  /// How `./bridge up` runs the server and handoff agent under launchd
  /// (`services`: label_prefix, start_at_login, crash-loop limits).
  final Map<String, dynamic>? services;

  /// Optional canonical directory every project path must stay inside.
  final String? workspaceRoot;

  /// The supervisor shown for [id] (explicit, else derived).
  String supervisorOf(String id) =>
      derivedSupervisor({'projects': [for (final p in projects) {'id': p.id, 'supervisor': p.supervisor}], 'chatgpt_handoff': chatgptHandoff}, id);

  ProjectConfig? project(String id) {
    for (final p in projects) {
      if (p.id == id) return p;
    }
    return null;
  }

  /// The projects that are not retired: what the Monitor lists and what approvals and automation work on.
  List<ProjectConfig> get activeProjects => [
    for (final p in projects)
      if (!p.retired) p,
  ];

  /// [project] unless it is unknown or retired.
  ProjectConfig? activeProject(String id) {
    final p = project(id);
    return p == null || p.retired ? null : p;
  }

  BridgeConfig withPublicUrl(String? url) => BridgeConfig(
    host: host,
    port: port,
    publicUrl: url,
    stateDir: stateDir,
    authMode: authMode,
    allowedOrigins: allowedOrigins,
    allowedRedirectPrefixes: allowedRedirectPrefixes,
    tunnel: tunnel,
    relay: relay,
    projects: projects,
    workspaceRoot: workspaceRoot,
    maxConcurrentTasks: maxConcurrentTasks,
    monitorAllowStop: monitorAllowStop,
    monitorAllowLaunch: monitorAllowLaunch,
    notifyMacos: notifyMacos,
    chatgptUrl: chatgptUrl,
    keepAwake: keepAwake,
    resumeRequiresLocal: resumeRequiresLocal,
    githubEvents: githubEvents,
    chatgptHandoff: chatgptHandoff,
    services: services,
  );

  static BridgeConfig load(String path) {
    final file = File(path);
    if (!file.existsSync()) {
      throw ConfigException(
        'Config file not found: $path. '
        'Copy config/bridge.example.json to config/bridge.json.',
      );
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(file.readAsStringSync());
    } on FormatException catch (e) {
      throw ConfigException('Invalid JSON in $path: ${e.message}');
    }
    if (decoded is! Map<String, dynamic>) {
      throw ConfigException('Config root must be a JSON object.');
    }
    return fromJson(decoded);
  }

  static BridgeConfig fromJson(Map<String, dynamic> json) {
    final host = (json['host'] as String?) ?? '127.0.0.1';
    final authJson = (json['auth'] as Map<String, dynamic>?) ?? const {};
    final authMode = switch (authJson['mode'] as String? ?? 'oauth') {
      'oauth' => AuthMode.oauth,
      'none' => AuthMode.none,
      final other => throw ConfigException('Unknown auth.mode "$other".'),
    };
    if (!_isLoopback(host)) {
      throw ConfigException(
        'host must be a loopback address (127.0.0.1, '
        '::1 or localhost). Expose the bridge through a tunnel instead.',
      );
    }
    if (authMode == AuthMode.none &&
        authJson['i_understand_no_auth_is_only_for_secure_mcp_tunnel'] !=
            true) {
      throw ConfigException(
        'auth.mode "none" is only safe behind OpenAI '
        'Secure MCP Tunnel (no public endpoint). Set '
        'auth.i_understand_no_auth_is_only_for_secure_mcp_tunnel to true '
        'to confirm.',
      );
    }

    final publicUrl = _normalizePublicUrl(json['public_url'] as String?);
    final defaults = ClaudeSettings.fromJson(
      (json['claude'] as Map<String, dynamic>?) ?? const {},
    );
    final agyDefaults = AgySettings.fromJson(
      (json['agy'] as Map<String, dynamic>?) ?? const {},
      claudeFallback: defaults,
    );
    final projectsJson = (json['projects'] as List?) ?? const [];
    if (projectsJson.isEmpty) {
      throw ConfigException('Register at least one project in "projects".');
    }
    String? workspaceRoot;
    final rawRoot = json['workspace_root'] as String?;
    if (rawRoot != null) {
      final dir = Directory(expandHome(rawRoot));
      if (!dir.isAbsolute || !dir.existsSync()) {
        throw ConfigException(
          'workspace_root must be an existing absolute directory.',
        );
      }
      workspaceRoot = dir.resolveSymbolicLinksSync();
    }
    final ids = <String>{};
    final projects = <ProjectConfig>[];
    for (final raw in projectsJson) {
      if (raw is! Map<String, dynamic>) {
        throw ConfigException('Each entry of "projects" must be an object.');
      }
      final p = _project(raw, defaults, agyDefaults);
      if (!ids.add(p.id)) {
        throw ConfigException('Duplicate project id "${p.id}".');
      }
      if (workspaceRoot != null &&
          p.path != workspaceRoot &&
          !p.path.startsWith('$workspaceRoot/')) {
        throw ConfigException(
          'Project "${p.id}" resolves outside workspace_root '
          '(${p.path} is not inside $workspaceRoot).',
        );
      }
      // Two projects may never share a worktree: one task per worktree is
      // what keeps executions from colliding. A retired project runs nothing
      // and keeps its entry only so it can be restored, so it may name a
      // worktree an active project now uses; restoring it (removing
      // "retired") is then refused here until the worktree is free.
      for (final o in projects) {
        if (o.retired || p.retired) continue;
        if (o.path == p.path ||
            o.path.startsWith('${p.path}/') ||
            p.path.startsWith('${o.path}/')) {
          throw ConfigException(
            'Projects "${o.id}" and "${p.id}" share a worktree '
            '(${o.path} / ${p.path}); each project needs its own.',
          );
        }
      }
      projects.add(p);
    }
    final supervisorIssue = supervisorProblem(json);
    if (supervisorIssue != null) throw ConfigException(supervisorIssue);

    return BridgeConfig(
      host: host,
      port: (json['port'] as num?)?.toInt() ?? 8787,
      publicUrl: publicUrl,
      stateDir: expandHome(
        (json['state_dir'] as String?) ?? '~/.ai-bridge',
      ),
      authMode: authMode,
      allowedOrigins: List<String>.from(
        (json['allowed_origins'] as List?) ??
            const ['https://chatgpt.com', 'https://chat.openai.com'],
      ),
      allowedRedirectPrefixes: List<String>.from(
        (authJson['allowed_redirect_prefixes'] as List?) ??
            const [
              'https://chatgpt.com/connector_platform_oauth_redirect',
              'https://chatgpt.com/connector/oauth/',
              'https://chat.openai.com/connector_platform_oauth_redirect',
              loopbackRedirectPrefix,
            ],
      ),
      relay: RelaySettings.parse(
        json['relay'] as Map<String, dynamic>?,
        port: (json['port'] as num?)?.toInt() ?? 8787,
      ),
      tunnel: TunnelSettings.parse(
        json['tunnel'] as Map<String, dynamic>?,
        port: (json['port'] as num?)?.toInt() ?? 8787,
      ),
      projects: projects,
      workspaceRoot: workspaceRoot,
      maxConcurrentTasks: (json['max_concurrent_tasks'] as num?)?.toInt() ?? 2,
      monitorAllowStop:
          (json['monitor'] as Map<String, dynamic>?)?['allow_stop'] == true,
      monitorAllowLaunch:
          (json['monitor'] as Map<String, dynamic>?)?['allow_launch'] != false,
      notifyMacos:
          (json['notifications'] as Map<String, dynamic>?)?['macos'] == true,
      chatgptUrl: _chatgptUrl(
        (json['notifications'] as Map<String, dynamic>?)?['chatgpt_url']
            as String?,
      ),
      keepAwake: json['keep_awake_while_running'] as bool? ?? true,
      resumeRequiresLocal:
          (json['automation']
              as Map<String, dynamic>?)?['resume_requires_local'] ==
          true,
      githubEvents: json['github_events'] as Map<String, dynamic>?,
      chatgptHandoff: json['chatgpt_handoff'] as Map<String, dynamic>?,
      services: json['services'] as Map<String, dynamic>?,
    );
  }

  static ProjectConfig _project(
    Map<String, dynamic> json,
    ClaudeSettings defaults, [
    AgySettings? agyDefaults,
  ]) {
    final id = json['id'] as String?;
    if (id == null || !RegExp(r'^[a-z0-9][a-z0-9_-]{0,63}$').hasMatch(id)) {
      throw ConfigException('Project id "$id" must match [a-z0-9][a-z0-9_-]*.');
    }
    final rawPath = json['path'] as String?;
    if (rawPath == null) throw ConfigException('Project "$id" needs a path.');
    final dir = Directory(expandHome(rawPath));
    if (!dir.isAbsolute) {
      throw ConfigException('Project "$id" path must be absolute.');
    }
    if (!dir.existsSync()) {
      throw ConfigException('Project "$id" path does not exist: $rawPath');
    }
    final canonical = dir.resolveSymbolicLinksSync();
    if (canonical == '/' || canonical == Platform.environment['HOME']) {
      throw ConfigException(
        'Project "$id" must be a project directory, not / or your home.',
      );
    }
    List<String> relList(String key, List<String> fallback) {
      final raw = json[key];
      final list = raw == null
          ? fallback
          : raw is String
          ? [raw]
          : List<String>.from(raw as List);
      for (final rel in list) {
        if (rel.startsWith('/') || rel.split('/').contains('..')) {
          throw ConfigException(
            'Project "$id" $key entry "$rel" must be a relative path '
            'inside the project.',
          );
        }
      }
      return list;
    }

    final verify = <List<String>>[];
    for (final cmd in (json['verify_commands'] as List?) ?? const []) {
      final argv = List<String>.from(cmd as List);
      if (argv.isEmpty) {
        throw ConfigException('Project "$id" has an empty verify command.');
      }
      verify.add(argv);
    }

    final initial = (json['initial_automation_state'] as String?) ?? 'enabled';
    if (!const {'enabled', 'paused', 'stopped'}.contains(initial)) {
      throw ConfigException(
        'Project "$id" initial_automation_state must be enabled, paused '
        'or stopped.',
      );
    }
    final branch = json['branch'] as String?;
    final allowedBranches = [
      for (final b in (json['allowed_branches'] as List?) ?? const [])
        if (b is String && b.trim().isNotEmpty)
          b.trim()
        else
          throw ConfigException('Project "$id" allowed_branches are strings.'),
    ];
    if (branch != null && branch.trim().isEmpty) {
      throw ConfigException('Project "$id" branch must not be empty.');
    }
    final claude = ClaudeSettings.fromJson(
      (json['claude'] as Map<String, dynamic>?) ?? const {},
      fallback: defaults,
    );
    final agy = AgySettings.fromJson(
      (json['agy'] as Map<String, dynamic>?) ?? const {},
      fallback: agyDefaults,
      claudeFallback: claude,
    );
    final defaultAgent = (json['default_agent'] as String?) ?? 'claude';
    if (!const {'claude', 'agy'}.contains(defaultAgent)) {
      throw ConfigException(
        'Project "$id" default_agent "$defaultAgent" must be claude or agy.',
      );
    }
    if (claude.effort != null &&
        !const {
          'low',
          'medium',
          'high',
          'xhigh',
          'max',
        }.contains(claude.effort)) {
      throw ConfigException(
        'Project "$id" effort "${claude.effort}" must be low, medium, '
        'high, xhigh or max.',
      );
    }
    if (agy.effort != null &&
        !const {
          'low',
          'medium',
          'high',
          'xhigh',
          'max',
        }.contains(agy.effort)) {
      throw ConfigException(
        'Project "$id" agy.effort "${agy.effort}" must be low, medium, '
        'high, xhigh or max.',
      );
    }

    return ProjectConfig(
      id: id,
      name: (json['name'] as String?) ?? id,
      defaultAgent: defaultAgent,
      branch: branch?.trim(),
      allowedBranches: allowedBranches,
      initialAutomationState: initial,
      milestoneNoun:
          (json['milestone_noun'] as String?)?.trim().isNotEmpty == true
          ? (json['milestone_noun'] as String).trim()
          : 'Milestone',
      legacyMilestonePattern: _legacyPattern(
        id,
        json['legacy_milestone_pattern'],
      ),
      path: canonical,
      statusFile: relList('status_file', const ['STATUS.md']).first,
      instructionFiles: relList('instruction_files', const []),
      contextFiles: relList('context_files', const []),
      sourceDocuments: relList('source_documents', const []),
      verifyCommands: verify,
      claude: claude,
      agy: agy,
      testingNotes: json['testing_notes'] as String?,
      appendSystemPrompt: json['append_system_prompt'] as String?,
      governance: _governance(id, json['governance']),
      retired: _retired(id, json['retired']),
      supervisor: json['supervisor'] is String ? json['supervisor'] as String : null,
      testCommandPatterns: [
        for (final p in (json['test_command_patterns'] as List?) ?? const [])
          RegExp(p as String),
      ],
      testArtifactRoots: [
        for (final r in (json['test_artifact_roots'] as List?) ?? const [])
          _artifactRoot(id, canonical, expandHome(r as String)),
      ],
      testBaselineFile: (json['test_baseline_file'] as String?) == null
          ? null
          : relList('test_baseline_file', const []).first,
      changeAwareTesting: json['change_aware_testing'] == true,
      testReuseInputs: relList('test_reuse_inputs', const []),
      reviewWatchPaths: [
        for (final w in (json['review_watch_paths'] as List?) ?? const [])
          WatchPath(
            (w as Map)['label'] as String? ?? '${w['pattern']}',
            RegExp(w['pattern'] as String),
          ),
      ],
    );
  }
}

bool _retired(String id, Object? raw) {
  if (raw == null) return false;
  if (raw is bool) return raw;
  throw ConfigException('Project "$id" retired must be true or false.');
}

Governance _governance(String id, Object? raw) {
  if (raw == null) return Governance.standard;
  for (final g in Governance.values) {
    if (raw == g.name) return g;
  }
  throw ConfigException('Project "$id" governance "$raw" must be "standard" or "simple".');
}

RegExp? _legacyPattern(String id, Object? raw) {
  if (raw == null) return null;
  try {
    final re = RegExp(raw as String, caseSensitive: false);
    if (RegExp('$raw|').firstMatch('')!.groupCount < 1) {
      throw const FormatException();
    }
    return re;
  } catch (_) {
    throw ConfigException(
      'Project "$id" legacy_milestone_pattern must be a valid regex with '
      'one capture group.',
    );
  }
}

String _artifactRoot(String id, String project, String root) {
  final abs = root.startsWith('/') ? root : '$project/$root';
  if (abs.split('/').contains('..')) {
    throw ConfigException(
      'Project "$id" test_artifact_roots entry "$root" may not contain "..".',
    );
  }
  final dir = Directory(abs);
  final real = dir.existsSync() ? dir.resolveSymbolicLinksSync() : abs;
  final home = Platform.environment['HOME'];
  if (real == '/' || real == home || real == '/private/tmp' || real == '/tmp') {
    throw ConfigException(
      'Project "$id" test_artifact_roots entry "$root" is too broad.',
    );
  }
  return real.endsWith('/') ? real.substring(0, real.length - 1) : real;
}

/// Only https://chatgpt.com/... links are accepted, so a notification click
/// can never be pointed at another site.
String? _chatgptUrl(String? url) {
  if (url == null || url.trim().isEmpty) return null;
  final u = Uri.tryParse(url.trim());
  if (u == null ||
      u.scheme != 'https' ||
      (u.host != 'chatgpt.com' && u.host != 'chat.openai.com') ||
      u.hasQuery ||
      u.hasFragment ||
      !RegExp(r'^[A-Za-z0-9/_-]*$').hasMatch(u.path)) {
    throw ConfigException(
      'notifications.chatgpt_url must be an https://chatgpt.com/... '
      'conversation link without query parameters.',
    );
  }
  return u.toString();
}

String expandHome(String path) {
  if (path == '~' || path.startsWith('~/')) {
    final home = Platform.environment['HOME'] ?? '';
    return home + path.substring(1);
  }
  return path;
}

bool _isLoopback(String host) =>
    host == '127.0.0.1' || host == '::1' || host == 'localhost';

String? _normalizePublicUrl(String? url) {
  if (url == null || url.trim().isEmpty) return null;
  final uri = Uri.tryParse(url.trim());
  if (uri == null || !uri.hasScheme || uri.host.isEmpty) {
    throw ConfigException('public_url "$url" is not a valid URL.');
  }
  final isLocal = _isLoopback(uri.host);
  if (uri.scheme != 'https' && !isLocal) {
    throw ConfigException('public_url must use https.');
  }
  var s = uri.replace(path: uri.path, query: null, fragment: null).toString();
  if (s.endsWith('/mcp')) s = s.substring(0, s.length - 4);
  while (s.endsWith('/')) {
    s = s.substring(0, s.length - 1);
  }
  return s;
}
