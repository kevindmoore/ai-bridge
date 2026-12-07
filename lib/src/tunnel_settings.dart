import 'dart:io';

/// How ChatGPT reaches the bridge.
enum TunnelMode {
  /// No tunnel managed by the bridge (public_url or local only).
  none,

  /// A Cloudflare Quick Tunnel (random trycloudflare.com URL that changes
  /// whenever the tunnel restarts), or a custom `command`.
  quick,

  /// A Cloudflare named tunnel: a fixed hostname in the user's own
  /// Cloudflare zone, authenticated by a credentials file kept outside the
  /// repository.
  named,
}

/// The named tunnel's settings (`tunnel.named` in the config).
class NamedTunnel {
  NamedTunnel({
    required this.hostname,
    required this.tunnel,
    required this.credentialsFile,
    required this.metrics,
    required this.cloudflared,
  });

  /// The stable public hostname, e.g. ai-bridge.example.com.
  final String hostname;

  /// The tunnel's name or UUID (as `cloudflared tunnel create` made it).
  final String tunnel;

  /// The tunnel credentials JSON (path only; never read by the bridge
  /// except to check that it exists and is private).
  final String credentialsFile;

  /// cloudflared's local metrics address; its /ready endpoint reports
  /// whether the tunnel holds live connections to Cloudflare.
  final String metrics;
  final String cloudflared;
}

String _expand(String p) => p.startsWith('~/')
    ? '${Platform.environment['HOME'] ?? ''}${p.substring(1)}'
    : p;

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$',
);
final _host = RegExp(
  r'^(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
);

/// `tunnel` in the bridge config. Backward compatible: a bare
/// `{"command": [...]}` is the quick tunnel it always was. Parsing never
/// throws: a broken named configuration is reported ([problem]) and the
/// tunnel is not started; the bridge never falls back to a quick tunnel.
class TunnelSettings {
  TunnelSettings._(this.mode, {this.quickCommand, this.named, this.problem});

  final TunnelMode mode;
  final List<String>? quickCommand;
  final NamedTunnel? named;

  /// Why the configured named tunnel cannot run, or null.
  final String? problem;

  static TunnelSettings none() => TunnelSettings._(TunnelMode.none);

  static TunnelSettings parse(Map<String, dynamic>? j, {required int port}) {
    if (j == null) return none();
    final mode =
        j['mode'] as String? ?? (j['command'] != null ? 'quick' : 'none');
    switch (mode) {
      case 'none':
        return none();
      case 'quick':
        return TunnelSettings._(
          TunnelMode.quick,
          quickCommand: j['command'] == null
              ? [
                  'cloudflared',
                  'tunnel',
                  '--no-autoupdate',
                  '--url',
                  'http://127.0.0.1:$port',
                ]
              : List<String>.from(j['command'] as List),
        );
      case 'named':
        final n = (j['named'] as Map?)?.cast<String, dynamic>() ?? const {};
        final host = '${n['hostname'] ?? ''}'.trim().toLowerCase();
        final tunnel = '${n['tunnel'] ?? ''}'.trim();
        String? problem;
        if (host.isEmpty || !_host.hasMatch(host)) {
          problem = 'tunnel.named.hostname "$host" is not a valid hostname';
        } else if (host.endsWith('trycloudflare.com')) {
          problem =
              'tunnel.named.hostname must be in your own Cloudflare zone, not trycloudflare.com';
        } else if (tunnel.isEmpty) {
          problem = 'tunnel.named.tunnel (the tunnel name or UUID) is missing';
        }
        final creds =
            n['credentials_file'] as String? ??
            (_uuid.hasMatch(tunnel) ? '~/.cloudflared/$tunnel.json' : null);
        if (problem == null && creds == null) {
          problem =
              'tunnel.named.credentials_file is missing (the JSON file '
              '`cloudflared tunnel create` wrote, e.g. ~/.cloudflared/<uuid>.json)';
        }
        return TunnelSettings._(
          TunnelMode.named,
          named: NamedTunnel(
            hostname: host,
            tunnel: tunnel,
            credentialsFile: _expand(creds ?? ''),
            metrics: n['metrics'] as String? ?? '127.0.0.1:20241',
            cloudflared: n['cloudflared'] as String? ?? 'cloudflared',
          ),
          problem: problem,
        );
    }
    return TunnelSettings._(
      TunnelMode.none,
      problem: 'tunnel.mode must be "quick", "named" or "none", not "$mode"',
    );
  }

  /// The fixed public origin (named tunnels only).
  String? get stableUrl =>
      named == null || problem != null ? null : 'https://${named!.hostname}';

  /// cloudflared's generated configuration for a named tunnel.
  static String configPath(String stateDir) =>
      '$stateDir/cloudflared/config.yml';

  /// The process the bridge runs (null: none, or a broken named config).
  List<String>? command(String stateDir) => switch (mode) {
    TunnelMode.none => null,
    TunnelMode.quick => quickCommand,
    TunnelMode.named =>
      problem != null
          ? null
          : [
              named!.cloudflared,
              'tunnel',
              '--no-autoupdate',
              '--metrics',
              named!.metrics,
              '--config',
              configPath(stateDir),
              'run',
            ],
  };

  /// cloudflared's ingress configuration: only the bridge's local listener
  /// for the one hostname; everything else gets 404.
  String yaml(int port) {
    final n = named!;
    return '''
# Generated by the AI Bridge; edit the bridge config instead.
tunnel: ${n.tunnel}
credentials-file: ${n.credentialsFile}
ingress:
  - hostname: ${n.hostname}
    service: http://127.0.0.1:$port
  - service: http_status:404
''';
  }

  /// Identifies the configured tunnel, so a restart never adopts a tunnel
  /// started under different settings.
  String get signature => switch (mode) {
    TunnelMode.none => 'none',
    TunnelMode.quick => 'quick ${quickCommand!.join(' ')}',
    TunnelMode.named => 'named ${named!.hostname} ${named!.tunnel}',
  };
}
