import 'dart:io';

/// `relay` in the bridge config: a fixed public hostname served by the
/// user's own VPS (Caddy for HTTPS) and an outbound SSH reverse tunnel
/// from this Mac. Independent of `tunnel` (quick or named Cloudflare),
/// which may keep running as a rollback.
///
/// ```json
/// "relay": {
///   "mode": "ssh_vps",
///   "hostname": "ai-bridge.example.com",
///   "ssh_host": "203.0.113.10",
///   "ssh_user": "bridge-relay",
///   "identity_file": "~/.ssh/claude_bridge_relay",
///   "remote_port": 18787,
///   "local_port": 8788,
///   "remote_monitor": false
/// }
/// ```
class RelaySettings {
  RelaySettings._({
    required this.enabled,
    this.hostname = '',
    this.sshHost = '',
    this.sshUser = 'bridge-relay',
    this.sshPort = 22,
    this.identityFile = '',
    this.knownHostsFile,
    this.remotePort = 18787,
    this.localPort = 8788,
    this.ssh = '/usr/bin/ssh',
    this.problem,
    this.remoteMonitor = false,
  });

  final bool enabled;

  /// `remote_monitor`: serve the dashboard at `https://<hostname>/monitor`
  /// behind the owner passphrase, read-only. Off by default; Caddy proxies
  /// `/monitor` only when the site was rendered with it on.
  final bool remoteMonitor;

  /// The public hostname Caddy serves (`https://<hostname>/mcp`).
  final String hostname;
  final String sshHost;
  final String sshUser;
  final int sshPort;

  /// The relay's dedicated private key (path only; never read).
  final String identityFile;

  /// The pinned VPS host key; null: `<state>/relay/known_hosts`.
  final String? knownHostsFile;

  /// The VPS loopback port Caddy proxies to (bound to 127.0.0.1 only).
  final int remotePort;

  /// The bridge's remote-only listener on this Mac that the tunnel
  /// forwards to: it accepts only requests for [hostname] that came
  /// through a proxy, so nothing arriving over the relay is ever treated
  /// as a local (dashboard) request.
  final int localPort;
  final String ssh;
  final String? problem;

  static RelaySettings none() => RelaySettings._(enabled: false);

  static final _host = RegExp(
    r'^(?=.{4,253}$)([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$',
  );
  static final _user = RegExp(r'^[a-z_][a-z0-9_-]{0,31}$');

  static String _expand(String p) => p.startsWith('~/')
      ? '${Platform.environment['HOME'] ?? ''}${p.substring(1)}'
      : p;

  static RelaySettings parse(Map<String, dynamic>? j, {required int port}) {
    if (j == null || (j['mode'] ?? 'none') == 'none') return none();
    if (j['mode'] != 'ssh_vps') {
      return RelaySettings._(
        enabled: false,
        problem: 'relay.mode must be "ssh_vps" or "none", not "${j['mode']}"',
      );
    }
    final host = '${j['hostname'] ?? ''}'.trim().toLowerCase();
    final sshHost = '${j['ssh_host'] ?? ''}'.trim();
    final user = '${j['ssh_user'] ?? 'bridge-relay'}'.trim();
    final remote = (j['remote_port'] as num?)?.toInt() ?? 18787;
    final local = (j['local_port'] as num?)?.toInt() ?? port + 1;
    String? problem;
    if (!_host.hasMatch(host)) {
      problem = 'relay.hostname "$host" is not a valid hostname';
    } else if (sshHost.isEmpty || sshHost.contains(RegExp(r'[\s@]'))) {
      problem = 'relay.ssh_host is missing or invalid';
    } else if (!_user.hasMatch(user) || user == 'root') {
      problem =
          'relay.ssh_user must be a dedicated, unprivileged account (not root)';
    } else if (remote < 1024 ||
        remote > 65535 ||
        local < 1024 ||
        local > 65535) {
      problem = 'relay.remote_port and relay.local_port must be 1024–65535';
    } else if (local == port) {
      problem = 'relay.local_port must differ from the bridge port';
    }
    return RelaySettings._(
      enabled: problem == null,
      hostname: host,
      sshHost: sshHost,
      sshUser: user,
      sshPort: (j['ssh_port'] as num?)?.toInt() ?? 22,
      identityFile: _expand(
        j['identity_file'] as String? ?? '~/.ssh/claude_bridge_relay',
      ),
      knownHostsFile: (j['known_hosts'] as String?) == null
          ? null
          : _expand(j['known_hosts'] as String),
      remotePort: remote,
      localPort: local,
      ssh: j['ssh'] as String? ?? '/usr/bin/ssh',
      problem: problem,
      remoteMonitor: j['remote_monitor'] == true,
    );
  }

  String get url => 'https://$hostname';

  String knownHosts(String stateDir) =>
      knownHostsFile ?? '$stateDir/relay/known_hosts';

  /// The OpenSSH client: no shell, no other forwarding, key only, the
  /// pinned host key, the user's ~/.ssh/config ignored, and an exit (so
  /// the bridge reconnects) when the forward cannot be bound or the
  /// connection goes quiet (sleep, Wi-Fi loss).
  List<String> command(String stateDir) => [
    ssh,
    '-N',
    '-T',
    '-F',
    '/dev/null',
    '-i',
    identityFile,
    '-p',
    '$sshPort',
    '-o',
    'IdentitiesOnly=yes',
    '-o',
    'BatchMode=yes',
    '-o',
    'PasswordAuthentication=no',
    '-o',
    'KbdInteractiveAuthentication=no',
    '-o',
    'StrictHostKeyChecking=yes',
    '-o',
    'UserKnownHostsFile=${knownHosts(stateDir)}',
    '-o',
    'GlobalKnownHostsFile=/dev/null',
    '-o',
    'UpdateHostKeys=no',
    '-o',
    'ExitOnForwardFailure=yes',
    '-o',
    'ServerAliveInterval=15',
    '-o',
    'ServerAliveCountMax=3',
    '-o',
    'ConnectTimeout=15',
    '-o',
    'TCPKeepAlive=yes',
    '-o',
    'ForwardAgent=no',
    '-o',
    'ForwardX11=no',
    '-o',
    'ControlMaster=no',
    '-o',
    'ControlPath=none',
    '-o',
    'LogLevel=ERROR',
    '-R',
    '127.0.0.1:$remotePort:127.0.0.1:$localPort',
    '$sshUser@$sshHost',
  ];

  String get signature =>
      'ssh_vps $hostname $sshUser@$sshHost:$sshPort $remotePort->$localPort';
}
