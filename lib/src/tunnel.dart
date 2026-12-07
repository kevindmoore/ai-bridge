import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'config.dart';
import 'execution/manager.dart';
import 'log.dart';
import 'tunnel_settings.dart';

final _quickTunnelUrl = RegExp(r'https://[a-z0-9-]+\.trycloudflare\.com');

/// Runs the configured tunnel (cloudflared) as its own detached process
/// with output in `tunnel.log`. A restarted bridge re-adopts a running
/// tunnel started with the same settings, so the public URL survives
/// bridge restarts.
///
/// Named tunnels (fixed hostname) are watched: cloudflared's /ready
/// endpoint tells whether it holds live connections to Cloudflare, and a
/// tunnel process that exits is restarted with bounded backoff (cloudflared
/// itself reconnects after network interruptions). A broken named
/// configuration is reported and never replaced by a quick tunnel.
class TunnelManager {
  TunnelManager(
    this.config, {
    this.backoff = const [5, 10, 20, 40, 80, 120],
    this.healthEvery = const Duration(seconds: 5),
  });

  final BridgeConfig config;

  /// Seconds before each restart of a named tunnel that exited.
  final List<int> backoff;
  final Duration healthEvery;
  int? _pid;
  bool _alive = false;
  bool? _connected;
  Timer? _health;
  bool _restarting = false;
  bool _stopped = false;

  String get _dir => config.stateDir;
  TunnelSettings get settings => config.tunnel;
  File get _pidFile => File('$_dir/tunnel.pid');
  File get _urlFile => File('$_dir/public_url');
  File get keepMarker => File('$_dir/keep_tunnel');
  static String statePath(String stateDir) => '$stateDir/tunnel.json';
  static String legacyPidPath(String stateDir) => '$stateDir/tunnel_legacy.pid';
  String get _logPath => '$_dir/tunnel.log';

  String? get publicUrl {
    if (config.publicUrl != null) return config.publicUrl;
    if (settings.mode == TunnelMode.named) return settings.stableUrl;
    return _urlFile.existsSync() ? _urlFile.readAsStringSync().trim() : null;
  }

  /// Dashboard view of the tunnel; never includes credentials.
  Map<String, Object?>? health() => settings.mode == TunnelMode.none
      ? null
      : {
          'running': _alive,
          'mode': settings.mode.name,
          'host': Uri.tryParse(publicUrl ?? '')?.host,
          'connected': ?_connected,
          'problem': ?settings.problem,
        };

  Map<String, Object?> _state() {
    final f = File(statePath(_dir));
    if (!f.existsSync()) return {};
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return {};
    }
  }

  void _record(Map<String, Object?> changes) {
    // After shutdown only its own final record: a check still awaiting a
    // probe when it stopped never overwrites "stopped" (nor writes into a
    // state folder that is gone).
    if (_stopped && changes['state'] != 'stopped') return;
    final f = File(statePath(_dir));
    final tmp = File('${f.path}.tmp')
      ..writeAsStringSync(
        const JsonEncoder.withIndent('  ').convert({
          ..._state(),
          'mode': settings.mode.name,
          'hostname': settings.named?.hostname,
          'changed_at': DateTime.now().toUtc().toIso8601String(),
          ...changes,
        }),
      );
    tmp.renameSync(f.path);
  }

  /// Why the named tunnel cannot start now (configuration or missing
  /// credentials), or null.
  String? namedProblem() {
    if (settings.mode != TunnelMode.named) return null;
    if (settings.problem != null) return settings.problem;
    final creds = File(settings.named!.credentialsFile);
    if (!creds.existsSync()) {
      return 'the tunnel credentials file ${creds.path} does not exist (run '
          'cloudflared tunnel create, see ./bridge tunnel setup)';
    }
    return null;
  }

  Future<void> startOrAdopt() async {
    if (settings.mode == TunnelMode.none) {
      if (settings.problem != null) {
        log('Tunnel not started: ${settings.problem}.');
      }
      return;
    }
    final problem = namedProblem();
    if (problem != null) {
      _record({'state': 'blocked', 'reason': problem, 'pid': null});
      log(
        'Named tunnel for ${settings.named?.hostname} NOT started: $problem. '
        'No temporary tunnel is used instead; the bridge stays local until '
        'this is fixed (./bridge doctor).',
      );
      return;
    }
    final existing = await runningPid(config);
    final signature = _state()['signature'] as String? ?? 'unknown';
    // A quick tunnel started by an older bridge (no signature recorded) is
    // adopted as before, so its URL survives the upgrade.
    final same =
        signature == settings.signature ||
        (signature == 'unknown' && settings.mode == TunnelMode.quick);
    if (existing != null && same) {
      if (signature == 'unknown') _record({'signature': settings.signature});
      _pid = existing;
      _record({'state': 'running', 'reason': null});
      log(
        'Re-using running tunnel (pid $existing); ChatGPT MCP server URL: '
        '${publicUrl ?? '(unknown)'}/mcp',
      );
    } else {
      if (existing != null) _retireOld(existing, signature);
      await _start();
    }
    _alive = true;
    _health = Timer.periodic(healthEvery, (_) => _check());
    unawaited(_check());
  }

  /// A tunnel started under other settings. A quick tunnel being replaced
  /// by a named one keeps running (the ChatGPT connector may still use its
  /// URL) until `./bridge tunnel retire-quick` or `./bridge down`.
  void _retireOld(int pid, String signature) {
    if (settings.mode == TunnelMode.named && !signature.startsWith('named')) {
      File(legacyPidPath(_dir)).writeAsStringSync('$pid');
      if (_urlFile.existsSync()) {
        _urlFile.renameSync('$_dir/public_url_legacy');
      }
      _pidFile.deleteSync();
      log(
        'Kept the previous temporary tunnel (pid $pid) running for the '
        'transition; stop it with ./bridge tunnel retire-quick once ChatGPT '
        'uses the stable URL.',
      );
      return;
    }
    Process.killPid(pid, ProcessSignal.sigterm);
    log('Stopped the tunnel started under different settings (pid $pid).');
  }

  Future<void> _start() async {
    final cmd = config.tunnelCommand!;
    if (settings.mode == TunnelMode.named) {
      final yml = File(TunnelSettings.configPath(_dir))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(settings.yaml(config.port));
      Process.runSync('chmod', ['600', yml.path]);
    } else if (_urlFile.existsSync()) {
      _urlFile.deleteSync();
    }
    final logFile = File(_logPath);
    final offset = logFile.existsSync() ? logFile.lengthSync() : 0;
    final p = await Process.start(
      '/bin/sh',
      [
        '-c',
        'log="\$1"; shift; exec "\$@" >>"\$log" 2>&1',
        'bridge-tunnel',
        _logPath,
        ...cmd,
      ],
      environment: childEnvironment('tunnel'),
      includeParentEnvironment: false,
      mode: ProcessStartMode.detached,
    );
    _pid = p.pid;
    _pidFile.writeAsStringSync('${p.pid}');
    _record({
      'state': 'running',
      'pid': p.pid,
      'signature': settings.signature,
      'started_at': DateTime.now().toUtc().toIso8601String(),
      'reason': null,
    });
    log(
      'Started ${settings.mode.name} tunnel ${cmd.first} (pid ${p.pid}); '
      'output in $_logPath.'
      '${settings.mode == TunnelMode.named ? ' ChatGPT MCP server URL: ${settings.stableUrl}/mcp' : ''}',
    );
    if (settings.mode == TunnelMode.quick) unawaited(_waitForUrl(offset));
  }

  Future<void> _check() async {
    if (_stopped || _restarting) return;
    final pid = _pid;
    final was = _alive;
    _alive = pid != null && await _isTunnel(pid, config);
    if (settings.mode == TunnelMode.named && _alive) {
      final ready = await readyCheck(settings.named!.metrics);
      if (ready != _connected) {
        _record({
          'connected': ready,
          if (ready) 'last_ready_at': DateTime.now().toUtc().toIso8601String(),
          if (!ready)
            'disconnected_at': DateTime.now().toUtc().toIso8601String(),
        });
        log(
          ready
              ? 'Named tunnel connected to Cloudflare (${settings.named!.hostname}).'
              : 'Named tunnel has no connection to Cloudflare; cloudflared keeps '
                    'reconnecting (the hostname stays the same).',
        );
      }
      _connected = ready;
    }
    if (was && !_alive) {
      log('Tunnel process exited; ChatGPT cannot reach the bridge.');
      if (settings.mode == TunnelMode.named) unawaited(_restart());
    }
  }

  /// Restarts an exited named tunnel with bounded backoff; five exits in
  /// ten minutes stop the retries (reported by status and doctor).
  Future<void> _restart() async {
    _restarting = true;
    try {
      final now = DateTime.now().toUtc();
      final recent = [
        for (final r in (_state()['restarts'] as List?) ?? const [])
          if (DateTime.tryParse('$r') case final t?)
            if (now.difference(t) < const Duration(minutes: 10))
              t.toIso8601String(),
      ];
      if (recent.length >= 5) {
        _record({
          'state': 'failed',
          'pid': null,
          'connected': false,
          'reason':
              'the named tunnel exited ${recent.length} times in 10 minutes; not '
              'restarting (see ./bridge logs tunnel, then ./bridge restart)',
        });
        log(
          'Named tunnel keeps exiting; stopped restarting it. See tunnel.log.',
        );
        return;
      }
      final wait = backoff[min(recent.length, backoff.length - 1)];
      _connected = false;
      _record({
        'state': 'restarting',
        'restarts': [...recent, now.toIso8601String()],
        'connected': false,
      });
      log('Restarting the named tunnel in $wait s (same hostname).');
      await Future<void>.delayed(Duration(seconds: wait));
      if (_stopped) return;
      final problem = namedProblem();
      if (problem != null) {
        _record({'state': 'blocked', 'reason': problem, 'pid': null});
        log('Named tunnel not restarted: $problem.');
        return;
      }
      await _start();
      _alive = true;
    } finally {
      _restarting = false;
    }
  }

  /// Whether cloudflared at [metrics] reports live Cloudflare connections.
  static Future<bool> readyCheck(String metrics) async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final req = await client
          .getUrl(Uri.parse('http://$metrics/ready'))
          .timeout(const Duration(seconds: 3));
      final res = await req.close().timeout(const Duration(seconds: 3));
      await res.drain<void>();
      return res.statusCode == 200;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  Future<void> _waitForUrl(int offset) async {
    if (config.publicUrl != null) return;
    for (var i = 0; i < 120; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final f = File(_logPath);
      if (!f.existsSync() || f.lengthSync() <= offset) continue;
      final raf = f.openSync();
      try {
        raf.setPositionSync(offset);
        final text = String.fromCharCodes(
          raf.readSync(f.lengthSync() - offset),
        );
        final m = _quickTunnelUrl.firstMatch(text);
        if (m != null) {
          _urlFile.writeAsStringSync(m[0]!);
          log('Tunnel is up. ChatGPT MCP server URL: ${m[0]}/mcp');
          return;
        }
      } finally {
        raf.closeSync();
      }
    }
    log('No tunnel URL found in $_logPath after 60 s.');
  }

  /// Called on bridge shutdown. The tunnel keeps running when a restart
  /// left the keep marker (`./bridge restart`).
  void shutdown() {
    if (_stopped) return; // Never twice (the keep marker is consumed once).
    _stopped = true;
    _health?.cancel();
    if (settings.mode == TunnelMode.none) return;
    if (keepMarker.existsSync()) {
      keepMarker.deleteSync();
      log('Leaving the tunnel running for the next bridge start.');
      return;
    }
    final pid = _pid;
    if (pid != null) Process.killPid(pid, ProcessSignal.sigterm);
    retireLegacy(_dir);
    for (final f in [_pidFile, _urlFile]) {
      if (f.existsSync()) f.deleteSync();
    }
    if (settings.mode == TunnelMode.named) {
      _record({'state': 'stopped', 'pid': null, 'connected': null});
    }
  }

  /// Stops a temporary tunnel kept running after a switch to a named one.
  static int? retireLegacy(String stateDir) {
    final f = File(legacyPidPath(stateDir));
    if (!f.existsSync()) return null;
    final pid = int.tryParse(f.readAsStringSync().trim());
    if (pid != null) {
      final cmd =
          '${Process.runSync('ps', ['-o', 'command=', '-p', '$pid']).stdout}';
      if (cmd.contains('cloudflared')) {
        Process.killPid(pid, ProcessSignal.sigterm);
      }
    }
    f.deleteSync();
    final url = File('$stateDir/public_url_legacy');
    if (url.existsSync()) url.deleteSync();
    return pid;
  }

  /// Pid of a running tunnel started by an earlier bridge, if any.
  static Future<int?> runningPid(BridgeConfig config) async {
    final f = File('${config.stateDir}/tunnel.pid');
    if (!f.existsSync()) return null;
    final pid = int.tryParse(f.readAsStringSync().trim());
    return pid != null && await _isTunnel(pid, config) ? pid : null;
  }

  static Future<bool> _isTunnel(int pid, BridgeConfig config) async {
    final cmd = config.tunnelCommand;
    if (cmd == null) return false;
    final r = await Process.run('ps', ['-o', 'stat=,command=', '-p', '$pid']);
    final line = (r.stdout as String).trim();
    if (r.exitCode != 0 || line.isEmpty || line.startsWith('Z')) return false;
    return line.contains(cmd.first.split('/').last);
  }
}
