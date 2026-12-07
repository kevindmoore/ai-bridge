import 'dart:convert';
import 'dart:io';
import 'dart:math';

/// The two background services `./bridge up` runs under launchd.
const serverService = 'server';
const agentService = 'handoff-agent';
const serviceNames = [serverService, agentService];

/// `services` in the bridge config: how launchd runs the bridge.
class ServiceSettings {
  ServiceSettings({
    this.labelPrefix = 'com.ai-bridge',
    this.startAtLogin = true,
    this.crashLoopStarts = 5,
    this.crashLoopMinutes = 10,
  });

  /// launchd labels are `<prefix>.server` and `<prefix>.handoff-agent`.
  final String labelPrefix;

  /// Start both services when the user logs in (the plists live in
  /// ~/Library/LaunchAgents); otherwise only `./bridge up` starts them.
  final bool startAtLogin;

  /// This many unexpected exits within [crashLoopMinutes] is a crash loop:
  /// the service stops restarting until `./bridge up`.
  final int crashLoopStarts;
  final int crashLoopMinutes;

  static ServiceSettings fromJson(Map<String, dynamic>? j) {
    if (j == null) return ServiceSettings();
    final prefix = j['label_prefix'] as String? ?? 'com.ai-bridge';
    if (!RegExp(r'^[A-Za-z0-9.-]+$').hasMatch(prefix)) {
      throw ArgumentError(
        'services.label_prefix may use letters, digits, . and -',
      );
    }
    return ServiceSettings(
      labelPrefix: prefix,
      startAtLogin: j['start_at_login'] as bool? ?? true,
      crashLoopStarts: (j['crash_loop_starts'] as num?)?.toInt() ?? 5,
      crashLoopMinutes: (j['crash_loop_minutes'] as num?)?.toInt() ?? 10,
    );
  }
}

String _now() => DateTime.now().toUtc().toIso8601String();

Map<String, Object?> _readJson(String path) {
  final f = File(path);
  if (!f.existsSync()) return {};
  try {
    return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
  } catch (_) {
    return {};
  }
}

void _writeJson(String path, Map<String, Object?> j) {
  final f = File(path)..parent.createSync(recursive: true);
  final tmp = File('${f.path}.$pid.tmp')
    ..writeAsStringSync(const JsonEncoder.withIndent('  ').convert(j));
  tmp.renameSync(f.path);
}

/// Whether [p] is a live process (not a zombie).
bool processAlive(int? p) {
  if (p == null || p <= 0) return false;
  final r = Process.runSync('ps', ['-o', 'stat=', '-p', '$p']);
  final s = '${r.stdout}'.trim();
  return r.exitCode == 0 && s.isNotEmpty && !s.startsWith('Z');
}

/// The parent process of [p], or null.
int? parentPid(int p) {
  final r = Process.runSync('ps', ['-o', 'ppid=', '-p', '$p']);
  return r.exitCode == 0 ? int.tryParse('${r.stdout}'.trim()) : null;
}

/// Whether [pid] is the process of the launchd job [job]: the job's own
/// program, or the child its launcher started (both services run under a
/// stable launcher).
bool ownedByJob(JobState? job, int? pid) =>
    job != null &&
    job.running &&
    pid != null &&
    (job.pid == pid || (job.pid != null && parentPid(pid) == job.pid));

/// The command line of [p], or null when it is not running.
String? processCommand(int p) {
  final r = Process.runSync('ps', ['-o', 'command=', '-p', '$p']);
  final s = '${r.stdout}'.trim();
  return r.exitCode == 0 && s.isNotEmpty ? s : null;
}

// ------------------------------------------------------------------ logs

/// Logs of the background services, all under `<state>/logs`.
String logsDir(String stateDir) => '$stateDir/logs';

/// Copy-and-truncate rotation, safe while another process (launchd, the
/// tunnel) appends to the file: keeps [keep] old copies of at most
/// [maxBytes] each.
void rotateLog(String path, {int maxBytes = 5 << 20, int keep = 2}) {
  final f = File(path);
  if (!f.existsSync() || f.lengthSync() <= maxBytes) return;
  for (var i = keep - 1; i >= 1; i--) {
    final older = File('$path.$i');
    if (older.existsSync()) older.renameSync('$path.${i + 1}');
  }
  f.copySync('$path.1');
  f.openSync(mode: FileMode.write).closeSync();
}

/// One line in `logs/services.log`: starts, crashes, backoff, crash
/// loops, blocks and stops of the background services.
void serviceLog(String stateDir, String service, String message) {
  final path = '${logsDir(stateDir)}/services.log';
  File(path).parent.createSync(recursive: true);
  rotateLog(path, maxBytes: 1 << 20);
  File(path).writeAsStringSync(
    '${_now()}  $service  $message\n',
    mode: FileMode.append,
    flush: true,
  );
}

/// Rotates every log the bridge writes (called at service start and
/// hourly by the server).
void rotateAllLogs(String stateDir) {
  for (final p in [
    '$stateDir/bridge.log',
    '$stateDir/bridge.out',
    '$stateDir/tunnel.log',
    '$stateDir/relay.log',
    for (final s in serviceNames) '${logsDir(stateDir)}/$s.log',
  ]) {
    try {
      rotateLog(p);
    } catch (_) {}
  }
}

// ----------------------------------------------------------------- guard

/// Crash tracking for a service run by launchd. launchd restarts a process
/// that exits unexpectedly; the process records each start in
/// `services/<name>.json`, notices that its previous run ended without a
/// clean stop, backs off, and stops for good (exit 0, which launchd does
/// not restart) on a crash loop or on a problem a restart cannot fix.
class ServiceGuard {
  ServiceGuard(
    this.stateDir,
    this.name, {
    ServiceSettings? settings,
    Future<void> Function(Duration)? sleep,
  }) : settings = settings ?? ServiceSettings(),
       _sleep = sleep ?? Future<void>.delayed;

  final String stateDir;
  final String name;
  final ServiceSettings settings;
  final Future<void> Function(Duration) _sleep;

  String get path => statePath(stateDir, name);
  static String statePath(String stateDir, String name) =>
      '$stateDir/services/$name.json';

  Map<String, Object?> read() => _readJson(path);

  void _set(String state, Map<String, Object?> extra) {
    _writeJson(path, {
      ...read(),
      'service': name,
      'state': state,
      'pid': pid,
      'changed_at': _now(),
      ...extra,
    });
  }

  /// Backoff before the [n]th start after consecutive unexpected exits.
  static Duration backoff(int n) =>
      n <= 0 ? Duration.zero : Duration(seconds: min(5 * (1 << (n - 1)), 120));

  /// Called first thing at startup. Returns null to proceed, or why the
  /// service must not run (a crash loop): the caller then exits 0.
  Future<String?> begin() async {
    final s = read();
    final window = Duration(minutes: settings.crashLoopMinutes);
    final now = DateTime.now().toUtc();
    final crashes = [
      for (final c in (s['crashes'] as List?) ?? const [])
        if (DateTime.tryParse('$c') case final t?)
          if (now.difference(t) < window) t.toIso8601String(),
    ];
    final previous = s['pid'] as int?;
    if ((s['state'] == 'running' ||
            s['state'] == 'starting' ||
            s['state'] == 'backoff' ||
            s['state'] == 'standby') &&
        previous != pid &&
        !processAlive(previous)) {
      crashes.add(now.toIso8601String());
      serviceLog(
        stateDir,
        name,
        'previous run (pid $previous, since ${s['started_at']}) exited unexpectedly',
      );
    }
    if (crashes.length >= settings.crashLoopStarts) {
      final why =
          '${crashes.length} unexpected exits within ${settings.crashLoopMinutes} '
          'minutes; not restarting. Check ./bridge logs, fix the cause, then '
          'run ./bridge up.';
      _set('crash_loop', {'reason': why, 'crashes': crashes});
      serviceLog(stateDir, name, 'CRASH LOOP: $why');
      return why;
    }
    final wait = backoff(crashes.length);
    if (wait > Duration.zero) {
      _set('backoff', {'crashes': crashes, 'reason': null});
      serviceLog(
        stateDir,
        name,
        'restarting after ${wait.inSeconds} s backoff',
      );
      await _sleep(wait);
    }
    _set('running', {
      'started_at': _now(),
      'crashes': crashes,
      'restarts': ((s['restarts'] as int?) ?? 0) + (crashes.isEmpty ? 0 : 1),
      'reason': null,
    });
    serviceLog(stateDir, name, 'started (pid $pid)');
    return null;
  }

  /// A problem a restart cannot fix (missing permission or
  /// configuration): recorded, and the caller exits 0 so launchd stops.
  void blocked(String reason, {Map<String, Object?> extra = const {}}) {
    _set('blocked', {'reason': reason, ...extra});
    serviceLog(stateDir, name, 'BLOCKED: $reason');
  }

  /// Running, but waiting (another instance owns the work).
  void standby(String reason) {
    if (read()['state'] == 'standby' && read()['reason'] == reason) return;
    _set('standby', {'reason': reason});
    serviceLog(stateDir, name, 'standby: $reason');
  }

  void running([Map<String, Object?> extra = const {}]) =>
      _set('running', {'reason': null, ...extra});

  /// A clean stop (SIGTERM from `./bridge down` or a restart).
  void stopped(String reason) {
    _set('stopped', {'reason': reason, 'stopped_at': _now()});
    serviceLog(stateDir, name, 'stopped: $reason');
  }

  /// `./bridge up`: forget earlier crashes and blocks.
  static void reset(String stateDir, String name) {
    final p = statePath(stateDir, name);
    final s = _readJson(p);
    if (s.isEmpty) return;
    _writeJson(p, {
      ...s,
      'state': processAlive(s['pid'] as int?) ? s['state'] : 'stopped',
      'crashes': const [],
      'reason': null,
      'reset_at': _now(),
    });
  }
}

// ------------------------------------------------------------ agent lock

/// Exclusive ownership of the handoff agent's event loop: one agent per
/// state directory, whether started by launchd or in a terminal.
class AgentLock {
  AgentLock(this.stateDir);
  final String stateDir;
  String get path => '$stateDir/chatgpt_handoff/agent.lock';

  /// The live owner's pid, or null.
  int? owner() {
    final f = File(path);
    if (!f.existsSync()) return null;
    final p = int.tryParse(f.readAsStringSync().trim());
    if (p == null || !processAlive(p)) return null;
    if (p == pid) return p;
    final cmd = processCommand(p) ?? '';
    return cmd.contains('chatgpt_handoff') ? p : null;
  }

  /// Takes the lock; false while another live agent holds it.
  bool acquire() {
    final f = File(path)..parent.createSync(recursive: true);
    for (var attempt = 0; attempt < 2; attempt++) {
      try {
        f.createSync(exclusive: true);
        f.writeAsStringSync('$pid', flush: true);
        return true;
      } on FileSystemException {
        final o = owner();
        if (o == pid) return true;
        if (o != null) return false;
        // Stale (owner gone): remove and try once more.
        try {
          f.deleteSync();
        } catch (_) {}
      }
    }
    return false;
  }

  void release() {
    final f = File(path);
    if (f.existsSync() && f.readAsStringSync().trim() == '$pid') {
      f.deleteSync();
    }
  }
}

// ---------------------------------------------------------------- launchd

/// What launchd reports for one job.
class JobState {
  JobState({required this.loaded, this.pid, this.state, this.lastExit});
  final bool loaded;
  final int? pid;
  final String? state;
  final String? lastExit;
  bool get running => pid != null && state == 'running';
}

/// Installs and controls the two LaunchAgents of the bridge in the user's
/// GUI session (`gui/<uid>`): no root, no system daemons.
class Launchd {
  Launchd({
    required this.stateDir,
    required this.settings,
    required this.root,
    required this.configPath,
    String? home,
    this.launchctl = '/bin/launchctl',
  }) : home = home ?? Platform.environment['HOME'] ?? '';

  final String stateDir;
  final ServiceSettings settings;

  /// The bridge repository (binaries in `<root>/build`).
  final String root;
  final String configPath;
  final String home;
  final String launchctl;

  static int uid() =>
      int.parse('${Process.runSync('/usr/bin/id', ['-u']).stdout}'.trim());

  String get domain => 'gui/${uid()}';
  String label(String service) => '${settings.labelPrefix}.$service';
  String target(String service) => '$domain/${label(service)}';

  String plistPath(String service) => settings.startAtLogin
      ? '$home/Library/LaunchAgents/${label(service)}.plist'
      : '$stateDir/launchd/${label(service)}.plist';

  /// The plist in the location not currently selected (removed on install).
  String _otherPlist(String service) => settings.startAtLogin
      ? '$stateDir/launchd/${label(service)}.plist'
      : '$home/Library/LaunchAgents/${label(service)}.plist';

  List<String> programArguments(String service) => service == serverService
      ? [
          // A stable identity for everything the server starts (Claude Code
          // and its tools, e.g. a test's headless Chrome): macOS attributes
          // their privacy requests to the job's program. The Dart binary
          // changes with every rebuild, and each new identity made macOS
          // record (and announce) its decisions again. This launcher holds
          // no grant (Accessibility stays with the agent's launcher).
          '$root/build/bridge_launcher_server',
          '$root/build/bridge_server',
          'serve',
          '--config',
          configPath,
        ]
      : [
          // The launcher is the job's program, so macOS asks the user to
          // grant Accessibility to it once (not to the Dart binary, which
          // changes with every rebuild).
          '$root/build/bridge_launcher',
          '$root/build/chatgpt_handoff',
          'agent',
          '--config',
          configPath,
        ];

  /// Only what the services need; never credentials or API variables.
  Map<String, String> environment(String service) {
    final env = Platform.environment;
    return {
      'PATH': env['PATH'] ?? '/usr/bin:/bin:/usr/sbin:/sbin',
      'HOME': home,
      'LANG': env['LANG'] ?? 'en_US.UTF-8',
      'BRIDGE_SERVICE': service,
      // Tests only: the agent writes handoffs to this file, not Chrome.
      'CHATGPT_HANDOFF_TEST_OUTBOX': ?env['CHATGPT_HANDOFF_TEST_OUTBOX'],
    };
  }

  String plist(String service) {
    String esc(String s) => s
        .replaceAll('&', '&amp;')
        .replaceAll('<', '&lt;')
        .replaceAll('>', '&gt;');
    final args = programArguments(
      service,
    ).map((a) => '    <string>${esc(a)}</string>').join('\n');
    final env = environment(service).entries
        .map(
          (e) => '    <key>${esc(e.key)}</key><string>${esc(e.value)}</string>',
        )
        .join('\n');
    final log = esc('${logsDir(stateDir)}/$service.log');
    return '''
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>${esc(label(service))}</string>
  <key>ProgramArguments</key>
  <array>
$args
  </array>
  <key>WorkingDirectory</key><string>${esc(root)}</string>
  <key>EnvironmentVariables</key>
  <dict>
$env
  </dict>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><dict><key>SuccessfulExit</key><false/></dict>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>ExitTimeOut</key><integer>60</integer>
  <key>AbandonProcessGroup</key><true/>
  <key>LimitLoadToSessionType</key><string>Aqua</string>
  <key>ProcessType</key><string>Interactive</string>
  <key>StandardOutPath</key><string>$log</string>
  <key>StandardErrorPath</key><string>$log</string>
</dict>
</plist>
''';
  }

  ProcessResult _ctl(List<String> args) => Process.runSync(launchctl, args);

  JobState state(String service) {
    final r = _ctl(['print', target(service)]);
    if (r.exitCode != 0) return JobState(loaded: false);
    final out = '${r.stdout}';
    String? field(String k) =>
        RegExp('^\\s*$k = (.+)\$', multiLine: true).firstMatch(out)?.group(1);
    return JobState(
      loaded: true,
      pid: int.tryParse(field('pid') ?? ''),
      state: field('state'),
      lastExit: field('last exit code'),
    );
  }

  bool installed(String service) => File(plistPath(service)).existsSync();

  /// Writes the plist (replacing an older one) and loads the job; a job
  /// already loaded with the same plist is left running.
  String up(String service) {
    final path = plistPath(service);
    final text = plist(service);
    final f = File(path)..parent.createSync(recursive: true);
    final changed = !f.existsSync() || f.readAsStringSync() != text;
    final other = File(_otherPlist(service));
    if (other.existsSync()) other.deleteSync();
    Directory(logsDir(stateDir)).createSync(recursive: true);
    _ctl(['enable', target(service)]);
    final s = state(service);
    if (s.loaded && !changed) {
      if (!s.running) _ctl(['kickstart', target(service)]);
      return s.running ? 'already running' : 'started';
    }
    if (s.loaded) {
      _ctl(['bootout', target(service)]);
      // bootout returns before launchd has finished removing the job; a
      // bootstrap meanwhile fails with "5: Input/output error". Wait for it
      // (this one request only).
      for (var i = 0; i < 100 && state(service).loaded; i++) {
        sleep(const Duration(milliseconds: 100));
      }
    }
    f.writeAsStringSync(text);
    final r = _ctl(['bootstrap', domain, path]);
    if (r.exitCode != 0 && !state(service).loaded) {
      throw StateError(
        'launchctl bootstrap ${label(service)} failed: ${'${r.stderr}'.trim()}',
      );
    }
    return s.loaded ? 'reloaded (configuration changed)' : 'started';
  }

  /// Stops the job (SIGTERM; launchd waits for it) and disables it so it
  /// stays stopped across logins until `./bridge up`.
  String down(String service) {
    final s = state(service);
    if (s.loaded) _ctl(['bootout', target(service)]);
    _ctl(['disable', target(service)]);
    return s.loaded ? 'stopped' : 'was not running';
  }

  /// Restarts a running job: SIGTERM (a clean exit, which launchd does not
  /// restart by itself), then an explicit start.
  ///
  /// A graceful stop can take as long as the work it finishes first (the
  /// agent completes a handoff that is being typed, the server lets a
  /// response go out): the old process is waited for until it has exited,
  /// however long that is, and only then is the job started. Starting it
  /// earlier did nothing (launchd ignores a start while the job runs), and
  /// the clean exit that followed left the service stopped.
  Future<String> restart(
    String service, {
    void Function(String)? progress,
  }) async {
    final s = state(service);
    if (!s.loaded) return up(service);
    if (s.pid != null) {
      Process.killPid(s.pid!, ProcessSignal.sigterm);
      var waited = 0;
      while (processAlive(s.pid)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        if (++waited % 100 == 0) {
          progress?.call(
            '${label(service)} is still finishing its current work '
            '(${waited ~/ 10} s); waiting for it to exit…',
          );
        }
      }
    }
    _ctl(['kickstart', target(service)]);
    for (var i = 0; i < 50 && !state(service).running; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    return state(service).running ? 'restarted' : 'restart requested';
  }
}
