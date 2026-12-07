/// Per-project supervisor setting (`supervisor` in a project entry of the
/// config): which agent supervises a project's runs. Pure functions over the
/// raw config JSON, so the CLI, the server's delivery gate and the config
/// loader read the setting the same way. No dependency on the config loader.
library;

const supervisorChatgpt = 'chatgpt';
const supervisorClaude = 'claude';
const supervisorValues = [supervisorChatgpt, supervisorClaude];

/// First port of the Claude channel listeners; project N (config order) gets
/// this plus N unless it sets `supervisor_channel_port`.
const defaultChannelBasePort = 8790;

/// Loopback redirect prefix Claude Code's MCP OAuth uses
/// (`http://localhost:<port>/callback`).
const loopbackRedirectPrefix = 'http://localhost:';

List<Map<String, dynamic>> _projects(Map<String, dynamic> raw) => [
  for (final p in (raw['projects'] as List?) ?? const [])
    if (p is Map<String, dynamic>) p,
];

/// Ids in `chatgpt_handoff.projects`.
List<String> handoffProjects(Map<String, dynamic> raw) => [
  for (final p
      in ((raw['chatgpt_handoff'] as Map?)?['projects'] as List?) ?? const [])
    '$p',
];

/// The explicit `supervisor` of [projectId], or null when unset.
String? explicitSupervisor(Map<String, dynamic> raw, String projectId) {
  for (final p in _projects(raw)) {
    if (p['id'] == projectId) {
      final s = p['supervisor'];
      return s is String && supervisorValues.contains(s) ? s : null;
    }
  }
  return null;
}

/// The supervisor shown for a project: the explicit setting, else derived
/// from today's config (in `chatgpt_handoff.projects` is chatgpt, otherwise
/// claude).
String derivedSupervisor(Map<String, dynamic> raw, String projectId) =>
    explicitSupervisor(raw, projectId) ??
    (handoffProjects(raw).contains(projectId)
        ? supervisorChatgpt
        : supervisorClaude);

/// Whether Claude channel delivery is ON for [projectId]. Only an EXPLICIT
/// `"supervisor": "claude"` turns it on (and turns ChatGPT-side event
/// delivery off): a derived value never changes how an existing project is
/// served, so upgrading cannot silently take a ChatGPT-supervised project
/// away from its supervisor.
bool claudeSupervised(Map<String, dynamic> raw, String projectId) =>
    explicitSupervisor(raw, projectId) == supervisorClaude;

/// The channel listener port for [projectId].
int channelPort(Map<String, dynamic> raw, String projectId) {
  final ps = _projects(raw);
  for (var i = 0; i < ps.length; i++) {
    if (ps[i]['id'] == projectId) {
      final explicit = ps[i]['supervisor_channel_port'];
      return explicit is num ? explicit.toInt() : defaultChannelBasePort + i;
    }
  }
  return defaultChannelBasePort;
}

/// A problem with the supervisor settings in [raw], or null. Exclusivity: a
/// project the Claude supervisor owns is never also in the ChatGPT handoff.
String? supervisorProblem(Map<String, dynamic> raw) {
  final handoff = handoffProjects(raw);
  final ports = <int, String>{};
  for (final p in _projects(raw)) {
    final id = '${p['id']}';
    final s = p['supervisor'];
    if (s != null && (s is! String || !supervisorValues.contains(s))) {
      return 'Project "$id" supervisor "$s" must be "chatgpt" or "claude".';
    }
    if (s == supervisorClaude && handoff.contains(id)) {
      return 'Project "$id" is supervised by Claude but is still in '
          'chatgpt_handoff.projects; a project has exactly one supervisor.';
    }
    final port = p['supervisor_channel_port'];
    if (port != null && (port is! int || port < 1024 || port > 65535)) {
      return 'Project "$id" supervisor_channel_port must be 1024-65535.';
    }
    final effective = channelPort(raw, id);
    final other = ports[effective];
    if (other != null) {
      return 'Projects "$other" and "$id" share channel port $effective.';
    }
    ports[effective] = id;
  }
  return null;
}

/// [raw] with [projectId] switched to [target] (a new map; [raw] is not
/// changed). Claude: removes the project from `chatgpt_handoff.projects`
/// (remembering that it was there and where) and adds the loopback redirect
/// prefix when the config lists prefixes explicitly. ChatGPT: the reverse,
/// restoring the handoff membership the project had before.
Map<String, dynamic> switchedConfig(
  Map<String, dynamic> raw,
  String projectId,
  String target,
) {
  final next = _deepCopy(raw) as Map<String, dynamic>;
  final project = _projects(next).firstWhere(
    (p) => p['id'] == projectId,
    orElse: () => throw ArgumentError('Unknown project "$projectId".'),
  );
  final hand = (next['chatgpt_handoff'] as Map?)?.cast<String, dynamic>();
  final list = [...handoffProjects(next)];
  if (target == supervisorClaude) {
    final at = list.indexOf(projectId);
    if (at >= 0) {
      project['supervisor_restore'] = {'chatgpt_handoff_index': at};
      list.removeAt(at);
    }
    project['supervisor'] = supervisorClaude;
    final auth = next['auth'];
    if (auth is Map && auth['allowed_redirect_prefixes'] is List) {
      final prefixes = (auth['allowed_redirect_prefixes'] as List);
      if (!prefixes.contains(loopbackRedirectPrefix)) {
        prefixes.add(loopbackRedirectPrefix);
      }
    }
  } else {
    final restore = project['supervisor_restore'];
    if (restore is Map && restore['chatgpt_handoff_index'] is int) {
      if (!list.contains(projectId)) {
        final i = restore['chatgpt_handoff_index'] as int;
        list.insert(i.clamp(0, list.length), projectId);
      }
    }
    project.remove('supervisor_restore');
    project['supervisor'] = supervisorChatgpt;
  }
  if (hand != null) {
    hand['projects'] = list;
    next['chatgpt_handoff'] = hand;
  }
  return next;
}

Object? _deepCopy(Object? v) => v is Map
    ? <String, dynamic>{for (final e in v.entries) '${e.key}': _deepCopy(e.value)}
    : v is List
    ? [for (final x in v) _deepCopy(x)]
    : v;
