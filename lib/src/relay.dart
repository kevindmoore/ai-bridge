import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'config.dart';
import 'execution/manager.dart';
import 'log.dart';
import 'relay_settings.dart';

/// An HTTP GET: (status or null when unreachable, body).
typedef RelayProbe = Future<(int?, String)> Function(String url);

Future<(int?, String)> _get(String url) async {
  const timeout = Duration(seconds: 10);
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final req = await client.getUrl(Uri.parse(url)).timeout(timeout);
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    return (
      res.statusCode,
      body.length > 2000 ? body.substring(0, 2000) : body,
    );
  } catch (_) {
    return (null, '');
  } finally {
    client.close(force: true);
  }
}

/// Why an ssh exit happened, from its stderr: problems a reconnect cannot
/// fix stop the relay (no repeated authentication attempts).
({bool fatal, String reason}) classifySshFailure(String stderr) {
  final e = stderr.toLowerCase();
  if (e.contains('permission denied (publickey') ||
      e.contains('too many authentication failures')) {
    return (
      fatal: true,
      reason:
          'the VPS rejected the relay key (not installed for the relay account, or revoked)',
    );
  }
  if (e.contains('host key verification failed') ||
      e.contains('remote host identification has changed') ||
      e.contains('host key is known for') ||
      e.contains('no ed25519 host key is known') ||
      e.contains('host key for') && e.contains('not known')) {
    return (
      fatal: true,
      reason:
          "the VPS host key does not match the pinned one (never accepted automatically; check it, then ./bridge relay setup)",
    );
  }
  if (e.contains('unprotected private key') ||
      e.contains('bad permissions') ||
      e.contains('load key') ||
      e.contains('no such identity')) {
    return (
      fatal: true,
      reason: 'the relay key file cannot be used (missing or not private)',
    );
  }
  if (e.contains('remote port forwarding failed')) {
    return (
      fatal: false,
      reason:
          'the VPS refused the forward (port still held by a previous session, or not permitted)',
    );
  }
  if (e.contains('could not resolve hostname')) {
    return (fatal: false, reason: 'no network (cannot resolve the VPS)');
  }
  if (e.contains('timed out') || e.contains('timeout, server')) {
    return (fatal: false, reason: 'the connection to the VPS timed out');
  }
  if (e.contains('connection refused')) {
    return (
      fatal: false,
      reason: 'the VPS refused SSH (rebooting or sshd down)',
    );
  }
  if (e.contains('network is unreachable') || e.contains('no route to host')) {
    return (fatal: false, reason: 'no network');
  }
  return (fatal: false, reason: 'the SSH connection ended');
}

/// How long this process's event loop could not run a timer on schedule. The loop is single threaded: a long synchronous
/// computation (hashing a large file, a Monitor read) stops the HTTP server, the relay listener and every timeout at once,
/// and when it ends all the overdue timeouts fire together. A probe that "timed out" across such a stall says nothing about
/// the tunnel, so the relay must be able to tell the two apart.
class LoopStallMeter {
  LoopStallMeter({this.period = const Duration(milliseconds: 250)}) {
    _timer = Timer.periodic(period, (_) {
      final late = _lateness();
      if (late > _worst) _worst = late;
      _last = DateTime.now();
    });
  }

  final Duration period;
  late final Timer _timer;
  DateTime _last = DateTime.now();
  Duration _worst = Duration.zero;

  // Includes a tick that is overdue right now but has not run yet (the loop is still, or only just, free).
  Duration _lateness() {
    final late = DateTime.now().difference(_last) - period;
    return late.isNegative ? Duration.zero : late;
  }

  /// The longest stall since the previous call (or since creation); starts a new window.
  Duration take() {
    final pending = _lateness();
    final worst = pending > _worst ? pending : _worst;
    _worst = Duration.zero;
    return worst;
  }

  void dispose() => _timer.cancel();
}

/// Runs and watches the outbound SSH reverse tunnel to the VPS (`relay`).
/// The ssh client is a detached process (output in `relay.log`): a bridge
/// restart re-adopts it, so a restart does not even reconnect. When it
/// exits (sleep, Wi-Fi loss, VPS reboot) it is restarted with bounded
/// backoff; failures a retry cannot fix (key rejected, host key changed)
/// stop it and are reported. An end-to-end probe through the public
/// hostname confirms the whole path (DNS, Caddy, VPS loopback, tunnel)
/// reaches this bridge; a path that went stale while ssh still runs is
/// reconnected.
class RelayManager {
  RelayManager(
    this.config, {
    required this.instance,
    this.backoff = const [5, 10, 20, 40, 80, 120],
    this.healthEvery = const Duration(seconds: 5),
    this.probeEvery = const Duration(seconds: 60),
    this.establishedAfter = const Duration(seconds: 20),
    RelayProbe? probe,
    LoopStallMeter? stalls,
    this.stallThreshold = const Duration(seconds: 1),
  }) : _probe = probe ?? _get,
       _stalls = stalls ?? LoopStallMeter();

  final BridgeConfig config;

  /// The bridge's per-process id that /healthz returns over the relay.
  final String instance;
  final List<int> backoff;
  final Duration healthEvery;
  final Duration probeEvery;
  final Duration establishedAfter;
  final RelayProbe _probe;
  final LoopStallMeter _stalls;

  /// A probe window in which the event loop was stalled at least this long is inconclusive (see [LoopStallMeter]).
  final Duration stallThreshold;

  RelaySettings get settings => config.relay;
  String get _dir => config.stateDir;
  File get _pidFile => File('$_dir/relay.pid');
  File get keepMarker => File('$_dir/keep_relay');
  String get _logPath => '$_dir/relay.log';
  static String statePath(String stateDir) => '$stateDir/relay.json';

  int? _pid;
  DateTime? _startedAt;
  int _logOffset = 0;
  bool _stopped = false;
  bool _restarting = false;
  int _failures = 0;
  int _probeFailures = 0;
  bool _publicSeen = false;
  Timer? _health;
  Timer? _probeTimer;

  Map<String, Object?> state() {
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
          ...state(),
          'hostname': settings.hostname,
          'changed_at': DateTime.now().toUtc().toIso8601String(),
          ...changes,
        }),
      );
    tmp.renameSync(f.path);
  }

  /// Why the relay cannot start (configuration, key, pinned host key).
  String? problem() {
    if (settings.problem != null) return settings.problem;
    final key = File(settings.identityFile);
    if (!key.existsSync()) {
      return 'the relay key ${settings.identityFile} does not exist (./bridge relay setup)';
    }
    if (key.statSync().mode & 63 != 0) {
      return 'the relay key ${settings.identityFile} is readable by other users (chmod 600)';
    }
    final kh = settings.knownHosts(_dir);
    final pinned = File(kh).existsSync()
        ? Process.runSync('ssh-keygen', [
                '-F',
                settings.sshPort == 22
                    ? settings.sshHost
                    : '[${settings.sshHost}]:${settings.sshPort}',
                '-f',
                kh,
              ]).exitCode ==
              0
        : false;
    if (!pinned) {
      return 'the VPS host key is not pinned in $kh (./bridge relay setup)';
    }
    return null;
  }

  Map<String, Object?>? health() =>
      !settings.enabled && settings.problem == null
      ? null
      : {
          'hostname': settings.hostname,
          'running': _pid != null,
          'state': state()['state'],
          'public_ok': state()['public_ok'],
        };

  Future<void> startOrAdopt() async {
    if (!settings.enabled) {
      if (settings.problem != null) {
        _record({'state': 'blocked', 'reason': settings.problem, 'pid': null});
        log('Relay not started: ${settings.problem}.');
      }
      return;
    }
    final p = problem();
    if (p != null) {
      _record({'state': 'blocked', 'reason': p, 'pid': null});
      log('Relay to ${settings.hostname} NOT started: $p.');
      return;
    }
    final existing = await runningPid(config);
    if (_stopped) return;
    if (existing != null && state()['signature'] == settings.signature) {
      _pid = existing;
      _startedAt =
          DateTime.tryParse('${state()['started_at']}') ??
          DateTime.now().toUtc();
      log(
        'Re-using the running relay (pid $existing) for ${settings.url}/mcp.',
      );
    } else {
      if (existing != null) {
        Process.killPid(existing, ProcessSignal.sigterm);
        log('Stopped a relay started under other settings (pid $existing).');
      }
      await _start();
    }
    if (_stopped) return;
    _health = Timer.periodic(healthEvery, (_) => _check());
    _probeTimer = Timer.periodic(probeEvery, (_) => probeNow());
  }

  Future<void> _start() async {
    // An ssh session of this very relay that outlived its pid record (a restart that overlapped a failed duplicate start
    // deletes the record) is healthy and holds the VPS port. Starting another can only be refused ("port still held"), in a
    // loop that never settles while the real relay carries traffic. Adopt it instead.
    final orphan = await orphanRelayPid(config);
    // Shut down meanwhile (a reconnect overlapping shutdown): start nothing.
    if (_stopped) return;
    if (orphan != null) {
      _pid = orphan;
      _startedAt = DateTime.now().toUtc();
      _pidFile.writeAsStringSync('$orphan');
      _failures = 0;
      _record({
        'state': 'connecting',
        'pid': orphan,
        'signature': settings.signature,
        'started_at': _startedAt!.toIso8601String(),
        'reason': null,
      });
      log('Adopted the running SSH relay (pid $orphan) that had lost its pid record, instead of starting a second one.');
      return;
    }
    final logFile = File(_logPath);
    _logOffset = logFile.existsSync() ? logFile.lengthSync() : 0;
    final p = await Process.start(
      '/bin/sh',
      [
        '-c',
        'log="\$1"; shift; exec "\$@" >>"\$log" 2>&1',
        'bridge-relay',
        _logPath,
        ...settings.command(_dir),
      ],
      environment: childEnvironment('relay'),
      includeParentEnvironment: false,
      mode: ProcessStartMode.detached,
    );
    if (_stopped) {
      // shutdown() ran while ssh was starting and could not see it: end it
      // here, or it would outlive the bridge holding the VPS port.
      Process.killPid(p.pid, ProcessSignal.sigterm);
      return;
    }
    _pid = p.pid;
    _startedAt = DateTime.now().toUtc();
    _pidFile.writeAsStringSync('${p.pid}');
    _record({
      'state': 'connecting',
      'pid': p.pid,
      'signature': settings.signature,
      'started_at': _startedAt!.toIso8601String(),
      'reason': null,
    });
    log(
      'Started the SSH relay (pid ${p.pid}) to ${settings.sshUser}@'
      '${settings.sshHost}: VPS 127.0.0.1:${settings.remotePort} → this Mac '
      '127.0.0.1:${settings.localPort}; public URL ${settings.url}/mcp.',
    );
  }

  String _newLog() {
    final f = File(_logPath);
    if (!f.existsSync() || f.lengthSync() <= _logOffset) return '';
    final raf = f.openSync();
    try {
      raf.setPositionSync(_logOffset);
      return utf8.decode(
        raf.readSync(f.lengthSync() - _logOffset),
        allowMalformed: true,
      );
    } finally {
      raf.closeSync();
    }
  }

  Future<void> _check() async {
    if (_stopped || _restarting || _pid == null) return;
    final checking = _pid!;
    final alive = await _isRelay(checking, config);
    // `ps` takes time and the health timer fires again meanwhile: under load two checks can both find the relay gone.
    // Only one may restart it. Two restarts start two ssh processes that both want the same forward on the VPS, each
    // refusing the other ("port still held by a previous session") in a loop that never settles.
    if (_stopped || _restarting || _pid != checking) return;
    if (alive) {
      if (state()['state'] == 'connecting' &&
          DateTime.now().toUtc().difference(_startedAt!) >= establishedAfter) {
        _record({
          'state': 'established',
          'established_at': DateTime.now().toUtc().toIso8601String(),
        });
        log('SSH relay established (forward bound on the VPS).');
        unawaited(probeNow());
      }
      return;
    }
    final lasted = DateTime.now().toUtc().difference(
      _startedAt ?? DateTime.now().toUtc(),
    );
    if (lasted >= const Duration(minutes: 5)) _failures = 0;
    final why = classifySshFailure(_newLog());
    unawaited(_restart(why.reason, fatal: why.fatal));
  }

  Future<void> _restart(String reason, {bool fatal = false}) async {
    if (_restarting) return;
    _restarting = true;
    try {
      _pid = null;
      if (_pidFile.existsSync()) _pidFile.deleteSync();
      if (fatal) {
        _record({
          'state': 'blocked',
          'reason': reason,
          'pid': null,
          'public_ok': false,
        });
        log('SSH relay stopped: $reason. Not retrying (./bridge doctor).');
        return;
      }
      // Recoverable failures (a refused forward while the VPS still holds
      // a previous session's port, network loss, timeouts) are retried
      // without a limit at the backoff's last interval.
      final wait = backoff[min(_failures, backoff.length - 1)];
      _failures++;
      _record({
        'state': 'reconnecting',
        'reason': reason,
        'pid': null,
        'public_ok': false,
        'next_attempt_at': DateTime.now()
            .toUtc()
            .add(Duration(seconds: wait))
            .toIso8601String(),
        'reconnects': ((state()['reconnects'] as int?) ?? 0) + 1,
      });
      log('SSH relay down ($reason); reconnecting in $wait s (same hostname).');
      await Future<void>.delayed(Duration(seconds: wait));
      if (_stopped) return;
      final p = problem();
      if (p != null) {
        _record({'state': 'blocked', 'reason': p});
        log('SSH relay not restarted: $p.');
        return;
      }
      await _start();
    } finally {
      _restarting = false;
    }
  }

  /// The public path end to end: https://hostname/healthz must answer from
  /// this bridge's relay listener. Three failures in a row after the path
  /// had worked mean a stale connection: ssh is restarted.
  Future<bool> probeNow() async {
    if (_stopped || _pid == null || state()['state'] != 'established') {
      return false;
    }
    _stalls.take();
    final (code, body) = await _probe('${settings.url}/healthz');
    final stalled = _stalls.take();
    var ok = false;
    try {
      final j = jsonDecode(body) as Map;
      ok = code == 200 && j['via'] == 'relay' && j['instance'] == instance;
    } catch (_) {}
    final now = DateTime.now().toUtc().toIso8601String();
    if (ok) {
      _publicSeen = true;
      _probeFailures = 0;
      _record({
        'public_ok': true,
        'last_public_ok_at': now,
        'public_error': null,
      });
    } else if (stalled >= stallThreshold) {
      // The Bridge itself could not run for this long, so neither a timeout nor a refused forward during the window is
      // evidence against the tunnel (the local listener could not accept either). Killing a healthy ssh here only
      // turns a busy Bridge into an outage: the VPS keeps the old forward for a while and refuses the new one.
      _record({
        'public_ok': null,
        'public_error':
            'inconclusive: this Bridge was busy for ${stalled.inSeconds}s during the check, so it could not answer; '
            'the tunnel was left running',
        'last_public_check_at': now,
      });
      log(
        'Public path check inconclusive: the Bridge event loop was stalled for ${stalled.inSeconds}s during it; the SSH relay was left running.',
      );
    } else {
      _probeFailures++;
      _record({
        'public_ok': false,
        'public_error': code == null
            ? 'no answer from ${settings.url}'
            : code == 200
            ? '${settings.url} answered, but not from this bridge'
            : 'HTTP $code from ${settings.url}',
        'last_public_check_at': now,
      });
      if (_publicSeen && _probeFailures >= 3 && _pid != null) {
        log(
          'Public path through the relay failed 3 times; reconnecting the SSH relay.',
        );
        Process.killPid(_pid!, ProcessSignal.sigterm);
        _probeFailures = 0;
      }
    }
    return ok;
  }

  /// Bridge shutdown: the relay keeps running across `./bridge restart`
  /// (keep marker); otherwise it is closed, which frees the VPS port.
  void shutdown() {
    if (_stopped) return;
    _stopped = true;
    _health?.cancel();
    _probeTimer?.cancel();
    _stalls.dispose();
    if (!settings.enabled) return;
    if (keepMarker.existsSync()) {
      keepMarker.deleteSync();
      log('Leaving the SSH relay running for the next bridge start.');
      return;
    }
    final pid = _pid;
    if (pid != null) Process.killPid(pid, ProcessSignal.sigterm);
    if (_pidFile.existsSync()) _pidFile.deleteSync();
    _record({'state': 'stopped', 'pid': null, 'public_ok': null});
  }

  static Future<int?> runningPid(BridgeConfig config) async {
    final f = File('${config.stateDir}/relay.pid');
    if (!f.existsSync()) return null;
    final pid = int.tryParse(f.readAsStringSync().trim());
    return pid != null && await _isRelay(pid, config) ? pid : null;
  }

  /// A live ssh process forwarding exactly this relay's ports to this relay's VPS user and host, whether or not the
  /// pid record names it.
  static Future<int?> orphanRelayPid(BridgeConfig config) async {
    final r = await Process.run('ps', ['-axo', 'pid=,stat=,command=']);
    if (r.exitCode != 0) return null;
    final forward = '127.0.0.1:${config.relay.remotePort}:127.0.0.1:${config.relay.localPort}';
    final target = '${config.relay.sshUser}@${config.relay.sshHost}';
    for (final line in const LineSplitter().convert(r.stdout as String)) {
      final m = RegExp(r'^\s*(\d+)\s+(\S+)\s+(.*)$').firstMatch(line);
      if (m == null || m.group(2)!.startsWith('Z')) continue;
      final cmd = m.group(3)!;
      if (cmd.contains('ssh') && cmd.contains('-R $forward') && cmd.contains(target) && !cmd.contains('bridge-relay ')) {
        return int.parse(m.group(1)!);
      }
    }
    return null;
  }

  static Future<bool> _isRelay(int pid, BridgeConfig config) async {
    final r = await Process.run('ps', ['-o', 'stat=,command=', '-p', '$pid']);
    final line = (r.stdout as String).trim();
    if (r.exitCode != 0 || line.isEmpty || line.startsWith('Z')) return false;
    return line.contains('ssh') &&
        line.contains(
          '127.0.0.1:${config.relay.remotePort}:127.0.0.1:${config.relay.localPort}',
        );
  }
}
