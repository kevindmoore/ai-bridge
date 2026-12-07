import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../http/mcp_activity.dart' show toolDiscovery;
import '../mcp/control_tools.dart' show ControlTools;
import '../mcp/review_tools.dart' show ReviewTools;
import '../relay.dart';
import '../review/review_claims.dart';
import '../tunnel.dart';
import '../tunnel_settings.dart';
import 'services.dart';

Map<String, Object?> _json(String path) {
  final f = File(path);
  if (!f.existsSync()) return {};
  try {
    return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
  } catch (_) {
    return {};
  }
}

/// An HTTP probe: (status code or null when unreachable, body).
/// Injectable so tests never touch the network.
typedef Probe = Future<(int?, String)> Function(String method, String url);

Future<(int?, String)> httpProbe(String method, String url) async {
  const timeout = Duration(seconds: 6);
  final client = HttpClient()..connectionTimeout = timeout;
  try {
    final req = await client.openUrl(method, Uri.parse(url)).timeout(timeout);
    if (method == 'POST') {
      req.headers.contentType = ContentType.json;
      req.write('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
    }
    final res = await req.close().timeout(timeout);
    final body = await res.transform(utf8.decoder).join().timeout(timeout);
    return (
      res.statusCode,
      body.length > 4000 ? body.substring(0, 4000) : body,
    );
  } catch (_) {
    return (null, '');
  } finally {
    client.close(force: true);
  }
}

Future<bool> dnsResolves(String host) async {
  try {
    return (await InternetAddress.lookup(host)).isNotEmpty;
  } catch (_) {
    return false;
  }
}

String _ago(Object? iso) {
  final t = DateTime.tryParse('$iso');
  if (t == null) return '-';
  final d = DateTime.now().toUtc().difference(t.toUtc());
  if (d.inSeconds < 90) return '${d.inSeconds} s ago';
  if (d.inMinutes < 90) return '${d.inMinutes} min ago';
  if (d.inHours < 48) return '${d.inHours} h ago';
  return '${d.inDays} days ago';
}

/// One problem and exactly what to do about it.
class Problem {
  Problem(this.message, this.fix, {this.severity = 'error'});
  final String message;
  final String fix;
  final String severity;
}

/// Everything `./bridge status` reports, collected from the bridge's own
/// files, launchd and two local HTTP probes (never ChatGPT's replies).
class SystemStatus {
  SystemStatus._(this.config, this.launchd);

  final BridgeConfig config;
  final Launchd? launchd;
  late Probe _probe;
  late Future<bool> Function(String host) _resolve;

  Future<Map<String, Object?>?> _probeJson(String url) async {
    final (code, body) = await _probe('GET', url);
    if (code != 200) return null;
    try {
      return (jsonDecode(body) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  final lines = <(String, String)>[];
  final problems = <Problem>[];
  late String summary;
  int exitCode = 0;

  bool serverRunning = false;
  bool serverHealthy = false;
  String agentState = 'stopped';

  String get state => config.stateDir;

  static Future<SystemStatus> collect(
    BridgeConfig config, {
    Launchd? launchd,
    bool probePublic = true,
    Probe? probe,
    Future<bool> Function(String host)? resolve,
  }) async {
    final s = SystemStatus._(config, launchd)
      .._probe = probe ?? httpProbe
      .._resolve = resolve ?? dnsResolves;
    await s._collect(probePublic);
    return s;
  }

  Future<void> _collect(bool probePublic) async {
    // ------------------------------------------------------------ server
    final pidFile = File('$state/bridge.pid');
    final pid = pidFile.existsSync()
        ? int.tryParse(pidFile.readAsStringSync().trim())
        : null;
    serverRunning =
        pid != null &&
        processAlive(pid) &&
        (processCommand(pid) ?? '').contains('bridge');
    final job = launchd?.state(serverService);
    final managed = ownedByJob(job, pid);
    final serverGuard = _json(ServiceGuard.statePath(state, serverService));
    serverHealthy =
        serverRunning &&
        (await _probe('GET', 'http://127.0.0.1:${config.port}/healthz')).$1 ==
            200;
    if (!serverRunning) {
      final g = serverGuard['state'];
      lines.add((
        'Bridge server',
        g == 'crash_loop' || g == 'blocked'
            ? 'Stopped (${g == 'blocked' ? 'blocked' : 'crash loop'}: ${serverGuard['reason']})'
            : job?.loaded == true
            ? 'Stopped (launchd is restarting it)'
            : 'Stopped',
      ));
      problems.add(
        Problem(
          'The bridge server is not running, so ChatGPT cannot reach Claude Code.',
          g == 'crash_loop' || g == 'blocked'
              ? 'Fix the cause shown above (./bridge logs), then ./bridge up'
              : './bridge up',
        ),
      );
    } else {
      lines.add((
        'Bridge server',
        '${serverHealthy ? 'Running' : 'Unhealthy (not answering /healthz)'} '
            '(${managed ? 'background service' : 'started from a terminal'}, pid $pid)',
      ));
      if (!serverHealthy) {
        problems.add(
          Problem(
            'The bridge server process is up but not answering.',
            './bridge restart (keeps the tunnel URL); details: ./bridge logs',
          ),
        );
      }
    }
    lines.add((
      'MCP endpoint',
      '${serverHealthy ? 'Healthy' : 'Unavailable'} (http://127.0.0.1:${config.port}/mcp)',
    ));

    // ------------------------------------------------------------ tunnel
    final ts = config.tunnel;
    final detail = serverHealthy
        ? await _probeJson('http://127.0.0.1:${config.port}/healthz/detail')
        : null;
    switch (ts.mode) {
      case TunnelMode.none:
        lines.add((
          'Tunnel',
          config.publicUrl == null
              ? (ts.problem == null
                    ? (config.relay.enabled
                          ? 'Cloudflare tunnel off (the VPS relay serves ChatGPT; rollback: ./bridge tunnel use quick)'
                          : 'Not configured')
                    : 'Not configured (${ts.problem})')
              : 'External (${config.publicUrl}/mcp)',
        ));
        if (ts.problem != null) {
          problems.add(
            Problem(
              'Tunnel configuration: ${ts.problem}.',
              'Fix "tunnel" in the config',
            ),
          );
        }
      case TunnelMode.quick:
        final urlFile = File('$state/public_url');
        final url =
            config.publicUrl ??
            (urlFile.existsSync() ? urlFile.readAsStringSync().trim() : null);
        final tunnelPid = await TunnelManager.runningPid(config);
        final reachable =
            tunnelPid != null &&
            url != null &&
            serverHealthy &&
            probePublic &&
            (await _probe('GET', '$url/healthz')).$1 == 200;
        lines.add((
          'Cloudflare tunnel',
          '${tunnelPid == null
              ? 'Disconnected (no tunnel process)'
              : url == null
              ? 'Starting (no tunnel URL yet)'
              : reachable
              ? 'Connected ($url/mcp)'
              : !probePublic
              ? 'Running ($url/mcp)'
              : 'Running but $url is not reachable'} — temporary quick tunnel (the URL changes when it restarts)',
        ));
        if (serverRunning &&
            (tunnelPid == null || (probePublic && !reachable))) {
          problems.add(
            Problem(
              'ChatGPT cannot reach the bridge through the tunnel.',
              './bridge restart (if the URL changes, update it in the ChatGPT '
                  'connector settings; a named tunnel avoids this: ./bridge tunnel setup)',
            ),
          );
        }
      case TunnelMode.named:
        await _named(detail, probePublic);
    }
    if (config.relay.enabled || config.relay.problem != null) {
      await _relayStatus(detail, probePublic);
    }
    final legacy = File(TunnelManager.legacyPidPath(state));
    if (legacy.existsSync() &&
        processAlive(int.tryParse(legacy.readAsStringSync().trim()))) {
      final u = File('$state/public_url_legacy');
      lines.add((
        'Temporary tunnel',
        'still running for the transition${u.existsSync() ? ' (${u.readAsStringSync().trim()})' : ''}',
      ));
      problems.add(
        Problem(
          'The previous temporary tunnel is still running for the switch.',
          'Once ChatGPT uses ${config.tunnel.stableUrl ?? 'the stable URL'}/mcp: ./bridge tunnel retire-quick',
          severity: 'info',
        ),
      );
    }
    final auth = (detail?['auth'] as Map?) ?? const {};
    if (detail != null) {
      final okAt = auth['last_authenticated_at'];
      final badAt = auth['last_rejected_at'];
      final failing =
          ((auth['rejected_since_last_success'] as int?) ?? 0) > 0 &&
          '$badAt'.compareTo('${okAt ?? ''}') > 0;
      lines.add((
        'ChatGPT authentication',
        okAt == null
            ? 'no authenticated request since the server started'
                  '${badAt == null ? '' : '; last rejected ${_ago(badAt)} (${auth['last_rejected_reason']})'}'
            : 'last authenticated request ${_ago(okAt)} (${auth['last_authenticated_client']})'
                  '${failing ? '; ${auth['rejected_since_last_success']} rejected since (${auth['last_rejected_reason']})' : ''}',
      ));
      if (failing) {
        problems.add(
          Problem(
            "ChatGPT's requests are being rejected (${auth['last_rejected_reason']}).",
            'Reconnect the AI Bridge connector in ChatGPT (it asks '
                'for your owner passphrase once)',
            severity: 'warning',
          ),
        );
      }
    }
    final activity = File('$state/mcp_activity.json');
    Map<String, Object?>? lastTool;
    if (activity.existsSync()) {
      try {
        final list = jsonDecode(activity.readAsStringSync()) as List;
        for (final x in list.reversed) {
          if (x is Map && x['kind'] == 'tool') {
            lastTool = x.cast<String, Object?>();
            break;
          }
        }
      } catch (_) {}
    }
    lines.add((
      'ChatGPT connection',
      lastTool == null
          ? 'no ChatGPT tool call recorded yet'
          : 'last tool call ${lastTool['tool']} ${_ago(lastTool['at'])}',
    ));
    // ChatGPT keeps the tool list it fetched until its connector is
    // refreshed: tools added since are served here but invisible there.
    final seen = toolDiscovery('$state/mcp_activity.json', {
      ...ControlTools.names,
      ...ReviewTools.names,
    });
    if (seen != null) {
      lines.add((
        'ChatGPT tool list',
        seen.missing.isEmpty
            ? seen.changed
                  ? 'names current (${seen.count} tools) but descriptions or schemas changed since ChatGPT fetched them ${_ago(seen.at)}'
                  : 'current (${seen.count} tools, fetched ${_ago(seen.at)})'
            : 'fetched ${_ago(seen.at)} with ${seen.count} tools; missing '
                  '${seen.missing.join(', ')}',
      ));
      if (seen.missing.isEmpty && seen.changed) {
        problems.add(
          Problem(
            'ChatGPT still shows tool descriptions or schemas from before the '
                'last Bridge update, so it can describe behavior that has changed.',
            'In ChatGPT, open Settings → Apps & Connectors → Claude Code '
                'Bridge and refresh it (ChatGPT re-reads tools only then)',
            severity: 'warning',
          ),
        );
      }
      if (seen.missing.isNotEmpty) {
        problems.add(
          Problem(
            'ChatGPT has not fetched the current tool list: it cannot see '
                '${seen.missing.join(', ')}.',
            'In ChatGPT, open Settings → Apps & Connectors → Claude Code '
                'Bridge and refresh it (ChatGPT re-reads tools only then)',
            severity: 'warning',
          ),
        );
      }
    }

    // ------------------------------------------------------- handoff agent
    final hand = config.chatgptHandoff;
    final control = _json('$state/chatgpt_handoff/control.json');
    final handoffOn = control['enabled'] == true;
    final beat = _json('$state/chatgpt_handoff/agent.json');
    final beatAt = DateTime.tryParse('${beat['heartbeat_at']}');
    final beating =
        beatAt != null &&
        DateTime.now().toUtc().difference(beatAt).inMinutes < 3 &&
        processAlive(beat['pid'] as int?);
    final agentGuard = _json(ServiceGuard.statePath(state, agentService));
    final agentJob = launchd?.state(agentService);
    final g = agentGuard['state'];
    final guardLive = processAlive(agentGuard['pid'] as int?);
    final ownedByService =
        beating && agentJob != null && agentGuard['pid'] == beat['pid'];
    if (hand == null) {
      agentState = 'not configured';
      lines.add((
        'Handoff agent',
        'Not configured (no chatgpt_handoff in the config)',
      ));
    } else if (beating) {
      agentState = 'running';
      final standby = g == 'standby' && guardLive;
      lines.add((
        'Handoff agent',
        'Running (${ownedByService ? 'background service' : 'started from a terminal'}, '
            'pid ${beat['pid']}, heartbeat ${_ago(beat['heartbeat_at'])})'
            '${standby ? '; background service on standby until it stops' : ''}',
      ));
      if (!ownedByService && guardLive && g == 'blocked') {
        problems.add(
          Problem(
            'The background handoff agent is waiting for macOS permission; '
                'until then only this terminal agent delivers handoffs.',
            '${agentGuard['reason']}',
            severity: 'warning',
          ),
        );
      }
      if ('${beat['conversation_url']}' != '${hand['conversation_url']}') {
        problems.add(
          Problem(
            'The running agent uses a different ChatGPT conversation than the config.',
            './bridge restart',
          ),
        );
      }
    } else if (guardLive &&
        (g == 'blocked' || g == 'backoff' || g == 'running')) {
      agentState = g == 'blocked' ? 'blocked' : 'starting';
      lines.add((
        'Handoff agent',
        g == 'blocked' ? 'Waiting: ${agentGuard['reason']}' : 'Starting',
      ));
      if (g == 'blocked') {
        problems.add(
          Problem(
            'Automatic handoffs are paused until macOS permission is granted.',
            '${agentGuard['reason']}',
          ),
        );
      }
    } else {
      agentState = g == 'crash_loop' ? 'crash loop' : 'stopped';
      lines.add((
        'Handoff agent',
        g == 'crash_loop'
            ? 'Stopped (crash loop: ${agentGuard['reason']})'
            : g == 'blocked'
            ? 'Stopped (${agentGuard['reason']})'
            : 'Stopped',
      ));
      if (handoffOn) {
        problems.add(
          Problem(
            'Handoff agent stopped. Automatic reviews unavailable: finished '
            'executions are not handed to ChatGPT.',
            g == 'crash_loop'
                ? 'Check ./bridge logs, fix the cause, then ./bridge up'
                : './bridge up',
          ),
        );
      }
    }
    final checks = (agentGuard['checks'] as Map?) ?? const {};
    if (beating && checks.isNotEmpty) {
      if (checks['chrome_running'] == false) {
        problems.add(
          Problem(
            'Google Chrome is not running, so handoffs cannot be delivered.',
            'Open Chrome with the ChatGPT conversation; failed handoffs can be '
                'resent with ./bridge chatgpt-handoff retry <event_id>',
            severity: 'warning',
          ),
        );
      } else if (checks['chrome_automation'] != null &&
          checks['chrome_automation'] != 'ok') {
        problems.add(
          Problem(
            '${checks['chrome_automation']}.',
            'Allow bridge_launcher to control Google Chrome in System Settings '
                '→ Privacy & Security → Automation, then ./bridge restart',
          ),
        );
      } else if (checks['conversation_tab_found'] == false) {
        problems.add(
          Problem(
            'The ChatGPT conversation is not open in Chrome.',
            'Open ${hand?['conversation_url']} in your normal Chrome window',
            severity: 'warning',
          ),
        );
      }
    }
    lines.add((
      'ChatGPT handoff',
      hand == null
          ? 'OFF (not configured)'
          : handoffOn
          ? 'ON since ${control['enabled_at']} (${control['delivered'] ?? 0} delivered)'
          : 'OFF',
    ));

    // ------------------------------------------------- per-project state
    final autonomy = <String>[];
    final automation = <String>[];
    for (final p in config.activeProjects) {
      final a = _json('$state/autonomy/${p.id}.json');
      autonomy.add('${p.id} ${a['enabled'] == true ? 'ON' : 'OFF'}');
      final au = _json('$state/automation/${p.id}.json');
      final st = '${au['state'] ?? 'enabled'}';
      if (st != 'enabled') automation.add('${p.id} $st');
      final d = a['last_decision'] as Map?;
      if (a['enabled'] == true && d?['decision'] == 'blocked') {
        problems.add(
          Problem(
            '${p.id}: the last autonomous continuation was blocked: ${d?['reason']}.',
            'See ./bridge autonomy status --project ${p.id}',
            severity: 'info',
          ),
        );
      }
    }
    lines.add(('Autonomous development', autonomy.join(', ')));
    if (automation.isNotEmpty) {
      lines.add(('Automation', automation.join(', ')));
    }

    // -------------------------------------------------------- executions
    final metas = <Map<String, Object?>>[];
    final dir = Directory('$state/executions');
    if (dir.existsSync()) {
      for (final d in dir.listSync().whereType<Directory>()) {
        final m = _json('${d.path}/meta.json');
        if (m.isNotEmpty) metas.add(m);
      }
    }
    metas.sort((a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'));
    final active = metas.where(
      (m) => const {'queued', 'running', 'finalizing'}.contains(m['state']),
    );
    lines.add((
      'Current execution',
      active.isEmpty
          ? 'none'
          : active
                .map(
                  (m) =>
                      '${m['id']} (${m['project_id']}, ${m['state']}, started ${_ago(m['started_at'] ?? m['created_at'])})',
                )
                .join('; '),
    ));
    final finished =
        metas
            .where(
              (m) => const {
                'completed',
                'failed',
                'cancelled',
              }.contains(m['state']),
            )
            .toList()
          ..sort(
            (a, b) => '${b['finished_at']}'.compareTo('${a['finished_at']}'),
          );
    final latest = finished.firstOrNull;
    lines.add((
      'Latest finished execution',
      latest == null
          ? 'none'
          : '${latest['id']} ${latest['state']} ${_ago(latest['finished_at'])}',
    ));
    Map? lastReview;
    String? lastReviewed;
    for (final m in finished.take(30)) {
      final r =
          _json('$state/executions/${m['id']}/completion.json')['review']
              as Map?;
      if (r == null ||
          (r['status'] != 'reviewed' && r['status'] != 'needs_correction') ||
          r['at'] == null) {
        continue;
      }
      if (lastReview == null ||
          '${r['at']}'.compareTo('${lastReview['at']}') > 0) {
        lastReview = r;
        lastReviewed = '${m['id']}';
      }
    }
    lines.add((
      'Last ChatGPT review',
      lastReview == null
          ? 'none'
          : '$lastReviewed: ${lastReview['status']}'
                '${lastReview['acceptance_met'] == true
                    ? ' (accepted)'
                    : lastReview['acceptance_met'] == false
                    ? ' (not accepted)'
                    : ''}'
                ' ${_ago(lastReview['at'])}',
    ));

    // ---------------------------------------------------------- handoffs
    final hdir = Directory('$state/chatgpt_handoff/handoffs');
    final recs = <Map<String, Object?>>[
      if (hdir.existsSync())
        for (final f in hdir.listSync().whereType<File>())
          if (f.path.endsWith('.json')) _json(f.path),
    ]..sort((a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'));
    final last = recs.firstOrNull;
    lines.add((
      'Latest handoff',
      last == null
          ? 'none'
          : '${last['event_id']}: ${last['state']}'
                '${last['submitted_at'] == null ? '' : ', sent ${_ago(last['submitted_at'])}'}',
    ));
    if (handoffOn) {
      final local = _json('$state/chatgpt_handoff/agent.json')['local'] as Map?;
      if (local != null && agentState == 'running') {
        lines.add((
          'Local handoff',
          local['available'] == true
              ? 'available (session unlocked, Chrome running)'
              : 'unavailable: ${local['reason']} (handoffs wait; nothing is lost)',
        ));
      }
      final cloud = cloudFallbackFor(state, config.chatgptHandoff);
      lines.add((
        'Cloud fallback',
        '${'${cloud['status']}'.replaceAll('_', ' ')}: ${cloud['reason']}',
      ));
    }
    final open = recs
        .take(20)
        .where(
          (r) => const {
            'pending',
            'waiting',
            'delivering',
            'failed',
            'uncertain',
          }.contains(r['state']),
        )
        .toList();
    if (open.isNotEmpty) {
      lines.add((
        'Pending or blocked handoffs',
        open
            .map(
              (r) =>
                  '${r['event_id']} ${r['state']}${r['error'] == null ? '' : ' (${r['error']})'}',
            )
            .join('; '),
      ));
      for (final r in open.where(
        (r) => r['state'] == 'failed' && r['submitted'] != true,
      )) {
        problems.add(
          Problem(
            'Handoff ${r['event_id']} was never sent: ${r['error']}.',
            './bridge chatgpt-handoff retry ${r['event_id']} (after fixing the cause)',
            severity: 'warning',
          ),
        );
      }
      for (final r in open.where((r) => r['state'] == 'uncertain')) {
        problems.add(
          Problem(
            'Handoff ${r['event_id']} may or may not have been posted (the agent '
                'stopped while sending); it is never resent automatically.',
            'Check the ChatGPT conversation; if it is missing, ask ChatGPT to '
                'review ${r['execution_id']}',
            severity: 'warning',
          ),
        );
      }
    }
    // A finished execution nobody handed to ChatGPT (agent was down).
    if (handoffOn && latest != null && agentState != 'running') {
      final handed = recs.any((r) => r['execution_id'] == latest['id']);
      final review =
          (_json('$state/executions/${latest['id']}/completion.json')['review']
              as Map?)?['status'];
      if (!handed && (review == null || review == 'not_reviewed')) {
        problems.add(
          Problem(
            'Execution ${latest['id']} finished ${_ago(latest['finished_at'])} '
                'and has not been handed to ChatGPT.',
            './bridge up (the agent hands it over when it starts)',
          ),
        );
      }
    }

    // ------------------------------------------------------------ summary
    final errors = problems.where((p) => p.severity == 'error').toList();
    summary = [
      serverRunning
          ? (serverHealthy ? 'Bridge running.' : 'Bridge unhealthy.')
          : 'Bridge stopped.',
      if (hand != null)
        switch (agentState) {
          'running' => 'Handoff agent running.',
          'blocked' => 'Handoff agent waiting for macOS permission.',
          'starting' => 'Handoff agent starting.',
          _ =>
            'Handoff agent ${agentState == 'crash loop' ? 'stopped after a crash loop' : 'stopped'}.',
        },
      if (hand != null && handoffOn && agentState != 'running')
        'Automatic reviews unavailable.',
      if (errors.isEmpty) 'No problems found.',
    ].join(' ');
    exitCode = !serverRunning ? 1 : (errors.isEmpty ? 0 : 2);
  }

  /// The named tunnel: configuration, cloudflared process, its connection
  /// to Cloudflare (/ready), DNS, public HTTPS and that MCP still demands
  /// authentication. A running cloudflared alone never counts as working.
  Future<void> _named(Map<String, Object?>? detail, bool probePublic) async {
    final n = config.tunnel.named!;
    final url = 'https://${n.hostname}';
    final t = _json(TunnelManager.statePath(state));
    final problem =
        config.tunnel.problem ??
        (File(n.credentialsFile).existsSync()
            ? null
            : 'the tunnel credentials file ${n.credentialsFile} does not exist');
    if (problem != null) {
      lines.add(('Named tunnel', 'NOT RUNNING ($url/mcp): $problem'));
      problems.add(
        Problem(
          'The named tunnel cannot start: $problem. No temporary tunnel is '
              'used instead.',
          './bridge tunnel setup shows the exact steps; then ./bridge restart',
        ),
      );
      return;
    }
    final pid = await TunnelManager.runningPid(config);
    final ready =
        pid != null &&
        (await _probe('GET', 'http://${n.metrics}/ready')).$1 == 200;
    lines.add((
      'Named tunnel',
      '$url/mcp — ${pid == null
          ? t['state'] == 'failed'
                ? 'cloudflared stopped after repeated exits'
                : t['state'] == 'restarting'
                ? 'cloudflared restarting'
                : 'cloudflared not running'
          : 'cloudflared running (pid $pid), ${ready ? 'connected to Cloudflare' : 'NOT connected to Cloudflare (it keeps retrying)'}'}',
    ));
    if (pid == null && serverRunning) {
      problems.add(
        Problem(
          'The named tunnel is not running${t['reason'] == null ? '' : ': ${t['reason']}'}.',
          './bridge logs tunnel, then ./bridge restart (the hostname stays the same)',
        ),
      );
    } else if (pid != null && !ready) {
      problems.add(
        Problem(
          'cloudflared runs but has no connection to Cloudflare (network '
              'outage, or the tunnel was deleted or its credentials revoked).',
          'Check the network and ./bridge logs tunnel; cloudflared reconnects by itself',
        ),
      );
    }
    if (!probePublic) return;
    final resolves = await _resolve(n.hostname);
    final health = resolves ? (await _probe('GET', '$url/healthz')).$1 : null;
    lines.add((
      'Public HTTPS',
      !resolves
          ? 'DNS for ${n.hostname} does not resolve'
          : health == 200
          ? 'reachable ($url)'
          : 'not reachable (${health == null ? 'no answer' : 'HTTP $health'})',
    ));
    if (!resolves) {
      problems.add(
        Problem(
          'DNS for ${n.hostname} does not resolve, so ChatGPT cannot connect.',
          'cloudflared tunnel route dns ${n.tunnel} ${n.hostname} (the domain '
              'must use Cloudflare DNS in your account; see ./bridge doctor)',
        ),
      );
      return;
    }
    if (health != 200) {
      problems.add(
        Problem(
          '$url is not reachable over HTTPS${health == null ? '' : ' (HTTP $health)'}.',
          health == 530 || health == 502
              ? 'Cloudflare cannot reach the tunnel: check cloudflared (./bridge logs tunnel)'
              : 'Check DNS and the tunnel (./bridge doctor)',
        ),
      );
      return;
    }
    // MCP must still demand authentication through the public hostname.
    final unauth = (await _probe('POST', '$url/mcp')).$1;
    lines.add((
      'Authentication',
      unauth == 401
          ? 'required (an unauthenticated MCP request was rejected)'
          : 'NOT ENFORCED: an unauthenticated MCP request got ${unauth == null ? 'no answer' : 'HTTP $unauth'}',
    ));
    if (unauth != 401) {
      problems.add(
        Problem(
          'SECURITY: $url/mcp did not reject an unauthenticated request.',
          'Run ./bridge down until fixed; check "auth": {"mode": "oauth"} in the config',
        ),
      );
    }
  }

  /// The VPS relay: the SSH tunnel process, then the public path end to
  /// end (DNS → Caddy → VPS loopback → tunnel → this bridge), then that
  /// MCP still demands authentication.
  Future<void> _relayStatus(
    Map<String, Object?>? detail,
    bool probePublic,
  ) async {
    final r = config.relay;
    if (r.problem != null) {
      lines.add(('VPS relay', 'NOT CONFIGURED: ${r.problem}'));
      problems.add(
        Problem(
          'VPS relay configuration: ${r.problem}.',
          'Fix "relay" in the config (./bridge relay setup)',
        ),
      );
      return;
    }
    final st = _json(RelayManager.statePath(state));
    final pid = await RelayManager.runningPid(config);
    final via = '${r.sshUser}@${r.sshHost}';
    lines.add((
      'VPS relay',
      '${r.url}/mcp via SSH to $via — ${pid != null
          ? st['state'] == 'established'
                ? 'connected (pid $pid)'
                : 'connecting (pid $pid)'
          : st['state'] == 'blocked'
          ? 'STOPPED: ${st['reason']}'
          : st['state'] == 'reconnecting'
          ? 'reconnecting (${st['reason']})'
          : 'not running'}',
    ));
    if (pid == null && serverRunning) {
      problems.add(
        Problem(
          st['state'] == 'blocked'
              ? 'The VPS relay stopped and will not retry: ${st['reason']}.'
              : st['state'] == 'reconnecting'
              ? 'The VPS relay is reconnecting: ${st['reason']}.'
              : 'The VPS relay is not running.',
          st['state'] == 'blocked'
              ? 'Fix it (./bridge doctor), then ./bridge restart'
              : st['state'] == 'reconnecting'
              ? 'Nothing; it retries with backoff (./bridge logs relay)'
              : './bridge restart',
          severity: st['state'] == 'reconnecting' ? 'warning' : 'error',
        ),
      );
    }
    if (!probePublic) {
      if (st['last_public_ok_at'] != null) {
        lines.add((
          'Public HTTPS',
          '${st['public_ok'] == true ? 'reachable' : 'NOT reachable (${st['public_error']})'}; last end-to-end success ${_ago(st['last_public_ok_at'])}',
        ));
      }
      return;
    }
    final resolves = await _resolve(r.hostname);
    final (code, body) = resolves
        ? await _probe('GET', '${r.url}/healthz')
        : (null, '');
    var mine = false;
    try {
      final j = jsonDecode(body) as Map;
      mine =
          code == 200 &&
          j['via'] == 'relay' &&
          j['instance'] == detail?['instance'];
    } catch (_) {}
    lines.add((
      'Public HTTPS',
      !resolves
          ? 'DNS for ${r.hostname} does not resolve'
          : mine
          ? 'reachable end to end (this bridge answered through the relay)'
          : code == 502
          ? 'Caddy answered, but the tunnel is not connected (HTTP 502)'
          : code == 200
          ? 'answered, but not by this bridge'
          : 'not reachable (${code == null ? 'no answer' : 'HTTP $code'})',
    ));
    if (!resolves) {
      problems.add(
        Problem(
          'DNS for ${r.hostname} does not resolve, so ChatGPT cannot connect.',
          'Add at Porkbun: type A, host "${r.hostname.split('.').first}", answer ${r.sshHost}, TTL 600',
        ),
      );
      return;
    }
    if (!mine) {
      problems.add(
        Problem(
          '${r.url} does not reach this bridge${code == null ? '' : ' (HTTP $code)'}.',
          code == 502
              ? 'The tunnel is down: ./bridge logs relay'
              : 'Check the Caddy site on the VPS and the relay (./bridge doctor)',
        ),
      );
      return;
    }
    final unauth = (await _probe('POST', '${r.url}/mcp')).$1;
    lines.add((
      'Authentication',
      unauth == 401
          ? 'required (an unauthenticated MCP request was rejected)'
          : 'NOT ENFORCED: an unauthenticated MCP request got ${unauth ?? 'no answer'}',
    ));
    if (unauth != 401) {
      problems.add(
        Problem(
          'SECURITY: ${r.url}/mcp did not reject an unauthenticated request.',
          'Run ./bridge down until fixed; check "auth": {"mode": "oauth"}',
        ),
      );
    }
  }

  String render() {
    final b = StringBuffer('$summary\n\n');
    final w = lines.fold<int>(0, (m, l) => l.$1.length > m ? l.$1.length : m);
    for (final (k, v) in lines) {
      b.writeln('  ${'$k:'.padRight(w + 2)}$v');
    }
    if (problems.isNotEmpty) {
      b.writeln('\nWhat needs attention:');
      for (final p in problems) {
        b
          ..writeln(
            '  - ${p.severity == 'error' ? '' : '(${p.severity}) '}${p.message}',
          )
          ..writeln('    Fix: ${p.fix}');
      }
    }
    return b.toString();
  }
}

/// One `./bridge doctor` finding.
class Check {
  Check(this.name, this.ok, this.detail, {this.fix, this.warning = false});
  final String name;
  final bool ok;
  final bool warning;
  final String detail;
  final String? fix;
}

/// Configuration and startup diagnosis beyond the status: binaries,
/// launchd jobs, PATH, duplicates, permissions recorded by the agent.
Future<List<Check>> doctor(
  BridgeConfig config, {
  required Launchd launchd,
  required String root,
  required String configPath,
  required Future<String> Function(String projectId) subscription,
}) async {
  final out = <Check>[];
  final state = config.stateDir;
  out.add(
    Check(
      'Configuration',
      true,
      '$configPath (${config.activeProjects.length} project(s)'
      '${config.projects.length == config.activeProjects.length ? '' : ', ${config.projects.length - config.activeProjects.length} retired'})',
    ),
  );
  for (final p in config.activeProjects) {
    final exists = Directory(p.path).existsSync();
    out.add(
      Check(
        'Project ${p.id}',
        exists,
        p.path,
        fix: exists ? null : 'Fix "path" for ${p.id} in the config',
      ),
    );
  }
  final pass = File('$state/owner_passphrase.json').existsSync();
  out.add(
    Check(
      'Owner passphrase',
      pass || config.authMode.name != 'oauth',
      pass ? 'set' : 'not set',
      fix: './bridge set-passphrase (in a terminal)',
    ),
  );
  for (final b in [
    'bridge_server',
    'chatgpt_handoff',
    'bridge_test',
    'bridge_launcher',
    'ax_helper',
  ]) {
    final f = File('$root/build/$b');
    out.add(
      Check(
        'Binary $b',
        f.existsSync(),
        f.existsSync() ? 'built' : 'missing',
        fix: 'Run any ./bridge command (it builds what is missing)',
      ),
    );
  }
  // The services get the PATH captured by ./bridge up.
  final path = Platform.environment['PATH'] ?? '';
  String? which(String exe) {
    if (exe.contains('/')) return File(exe).existsSync() ? exe : null;
    for (final d in path.split(':')) {
      if (File('$d/$exe').existsSync()) return '$d/$exe';
    }
    return null;
  }

  for (final p in config.activeProjects) {
    final exe = p.claude.executable;
    final found = which(exe);
    out.add(
      Check(
        'Claude Code for ${p.id}',
        found != null,
        found ?? '$exe not on PATH',
        fix: 'Install Claude Code or set claude.executable to its full path',
      ),
    );
    if (found != null) {
      final s = await subscription(p.id);
      out.add(
        Check(
          'Subscription-only auth (${p.id})',
          s.startsWith('OK'),
          s,
          fix: 'Log in with claude.ai (claude /login); never an API key',
        ),
      );
    }
  }
  out.addAll(await tunnelChecks(config, root: root));
  out.addAll(await relayChecks(config, root: root));
  if (config.tunnelCommand != null) {
    final t = which(config.tunnelCommand!.first);
    out.add(
      Check(
        'Tunnel program',
        t != null,
        t ?? '${config.tunnelCommand!.first} not found',
        fix: 'brew install cloudflared',
      ),
    );
  }
  // launchd jobs.
  for (final s in serviceNames) {
    final job = launchd.state(s);
    final installed = launchd.installed(s);
    out.add(
      Check(
        'Background service ${launchd.label(s)}',
        job.loaded || !installed,
        !installed
            ? 'not installed (./bridge up installs it)'
            : job.running
            ? 'loaded, running (pid ${job.pid}); ${launchd.settings.startAtLogin ? 'starts at login' : 'does not start at login'}'
            : 'installed, not running (last exit ${job.lastExit ?? '-'})',
        fix: './bridge up',
        warning: !installed,
      ),
    );
    final g = _json(ServiceGuard.statePath(state, s));
    if (g['state'] == 'crash_loop' || g['state'] == 'blocked') {
      out.add(
        Check(
          '$s guard',
          false,
          '${g['state']}: ${g['reason']}',
          fix: 'Fix the cause, then ./bridge up',
        ),
      );
    }
    final crashes = ((g['crashes'] as List?) ?? const []).length;
    if (crashes > 0) {
      out.add(
        Check(
          '$s restarts',
          true,
          '$crashes unexpected exit(s) recently (see ./bridge logs)',
          warning: true,
        ),
      );
    }
  }
  // Duplicates.
  final ps = '${Process.runSync('ps', ['-axo', 'pid=,command=']).stdout}';
  int count(bool Function(String) f) => ps.split('\n').where(f).length;
  // The launcher's own command line names the server it supervises; only
  // the server processes count (as for the agent below).
  final servers = count(
    (l) =>
        l.contains('bridge_server serve') &&
        l.contains(configPath) &&
        !l.contains('bridge_launcher'),
  );
  final agents = count(
    (l) =>
        l.contains('chatgpt_handoff agent') &&
        l.contains(configPath) &&
        !l.contains('bridge_launcher'),
  );
  out.add(
    Check(
      'Single bridge server',
      servers <= 1,
      '$servers running',
      fix: './bridge down, then ./bridge up',
    ),
  );
  out.add(
    Check(
      'Single handoff agent',
      agents <= 1,
      '$agents running (a second one waits on standby and never delivers)',
      fix: './bridge down, then ./bridge up',
      warning: agents > 1,
    ),
  );
  // Handoff.
  final hand = config.chatgptHandoff;
  if (hand != null) {
    final checks =
        (_json(ServiceGuard.statePath(state, agentService))['checks']
            as Map?) ??
        const {};
    if (checks.isEmpty) {
      out.add(
        Check(
          'Handoff agent permissions',
          true,
          'not yet checked by the background agent (./bridge up runs it)',
          warning: true,
        ),
      );
    } else {
      out.add(
        Check(
          'Accessibility (bridge_launcher)',
          checks['accessibility'] == true,
          checks['accessibility'] == true ? 'granted' : 'not granted',
          fix:
              'System Settings → Privacy & Security → Accessibility: switch on bridge_launcher ($root/build/bridge_launcher)',
        ),
      );
      out.add(
        Check(
          'Chrome automation',
          checks['chrome_automation'] == 'ok',
          '${checks['chrome_automation'] ?? (checks['chrome_running'] == false ? 'Chrome not running' : 'not checked')}',
          fix:
              'System Settings → Privacy & Security → Automation: allow bridge_launcher to control Google Chrome',
          warning: checks['chrome_running'] == false,
        ),
      );
      out.add(
        Check(
          'Conversation tab',
          checks['conversation_tab_found'] == true,
          checks['conversation_tab_found'] == true
              ? 'open in Chrome'
              : 'not found',
          fix: 'Open ${hand['conversation_url']} in Chrome',
          warning: true,
        ),
      );
    }
  }
  var bytes = 0;
  final logs = Directory(logsDir(state));
  for (final f in [
    if (logs.existsSync()) ...logs.listSync().whereType<File>(),
    for (final n in ['bridge.log', 'bridge.out', 'tunnel.log'])
      File('$state/$n'),
  ]) {
    if (f.existsSync()) bytes += f.lengthSync();
  }
  out.add(
    Check(
      'Log size',
      bytes < 100 << 20,
      '${(bytes / (1 << 20)).toStringAsFixed(1)} MB (rotated at 5 MB per log)',
    ),
  );
  return out;
}

/// The authoritative name servers of [host]'s registered domain (naive:
/// the last two labels), via dig; null when they cannot be looked up.
Future<List<String>?> nameServers(String host) async {
  final labels = host.split('.');
  final apex = labels.length <= 2
      ? host
      : labels.sublist(labels.length - 2).join('.');
  try {
    final r = await Process.run('dig', [
      '+short',
      '+time=3',
      '+tries=2',
      'NS',
      apex,
    ]).timeout(const Duration(seconds: 15));
    if (r.exitCode != 0) return null;
    final ns = '${r.stdout}'
        .split('\n')
        .map((l) => l.trim().toLowerCase())
        .where((l) => l.isNotEmpty)
        .toList();
    return ns.isEmpty ? null : ns;
  } catch (_) {
    return null;
  }
}

/// Doctor checks of the tunnel configuration. Read-only: never contacts
/// the Cloudflare API and never reads the credentials' contents.
Future<List<Check>> tunnelChecks(
  BridgeConfig config, {
  required String root,
  Future<List<String>?> Function(String host)? ns,
  Future<bool> Function(String host)? resolve,
}) async {
  final out = <Check>[];
  final t = config.tunnel;
  switch (t.mode) {
    case TunnelMode.none:
      out.add(
        Check(
          'Tunnel',
          t.problem == null,
          t.problem ?? 'none managed by the bridge',
          fix: 'Fix "tunnel" in the config',
          warning: t.problem == null,
        ),
      );
    case TunnelMode.quick:
      out.add(
        Check(
          'Tunnel',
          true,
          'temporary quick tunnel: its URL changes whenever it restarts',
          fix: 'For a fixed URL: ./bridge tunnel setup',
          warning: true,
        ),
      );
    case TunnelMode.named:
      final n = t.named!;
      out.add(
        Check(
          'Named tunnel configuration',
          t.problem == null,
          t.problem ?? '${n.hostname} → tunnel ${n.tunnel}',
          fix:
              'Fix "tunnel": {"mode": "named", "named": {...}} (./bridge tunnel setup)',
        ),
      );
      final creds = File(n.credentialsFile);
      if (!creds.existsSync()) {
        out.add(
          Check(
            'Tunnel credentials',
            false,
            '${n.credentialsFile} does not exist',
            fix:
                'cloudflared tunnel create ${n.tunnel} (see ./bridge tunnel setup)',
          ),
        );
      } else {
        final private = creds.statSync().mode & 63 == 0;
        final inRepo = creds.absolute.path.startsWith('$root/');
        out.add(
          Check(
            'Tunnel credentials',
            private && !inRepo,
            '${n.credentialsFile} (${private ? 'private' : 'readable by other users'}'
                '${inRepo ? ', INSIDE the repository' : ', outside the repository'}; contents not read)',
            fix: inRepo
                ? 'Move it outside the repository (e.g. ~/.cloudflared) and update credentials_file'
                : 'chmod 600 ${n.credentialsFile}',
          ),
        );
      }
      final servers = await (ns ?? nameServers)(n.hostname);
      final cloudflare =
          servers?.every(
            (s) =>
                s.endsWith('.ns.cloudflare.com.') ||
                s.endsWith('.ns.cloudflare.com'),
          ) ??
          false;
      out.add(
        Check(
          'DNS managed by Cloudflare',
          cloudflare,
          servers == null
              ? 'name servers of ${n.hostname} could not be looked up'
              : '${n.hostname.split('.').skip(n.hostname.split('.').length - 2).join('.')} uses ${servers.join(', ')}',
          fix:
              'A named tunnel hostname must be in a zone managed by your '
              'Cloudflare account: add the domain in the Cloudflare dashboard '
              '(free plan) and switch its name servers at the registrar to the '
              'two Cloudflare assigns, or use a hostname in a domain already on '
              'Cloudflare',
        ),
      );
      final resolves = await (resolve ?? dnsResolves)(n.hostname);
      out.add(
        Check(
          'Hostname resolves',
          resolves,
          resolves ? n.hostname : '${n.hostname} has no DNS record',
          fix: 'cloudflared tunnel route dns ${n.tunnel} ${n.hostname}',
        ),
      );
      final cert = File(
        '${Platform.environment['HOME']}/.cloudflared/cert.pem',
      );
      out.add(
        Check(
          'cloudflared login',
          true,
          cert.existsSync()
              ? 'logged in (needed only to create tunnels and DNS routes)'
              : 'not logged in (needed only for setup: cloudflared tunnel login)',
          warning: !cert.existsSync(),
        ),
      );
  }
  return out;
}

/// Doctor checks of the VPS relay. Read-only: the key's contents are never
/// read, the VPS is not contacted (the relay's own state shows the last
/// connection result).
Future<List<Check>> relayChecks(
  BridgeConfig config, {
  required String root,
  Future<List<InternetAddress>> Function(String host)? lookup,
}) async {
  final r = config.relay;
  if (!r.enabled && r.problem == null) return const [];
  final out = <Check>[];
  out.add(
    Check(
      'VPS relay configuration',
      r.problem == null,
      r.problem ??
          '${r.url}/mcp via ${r.sshUser}@${r.sshHost}:${r.sshPort}, VPS 127.0.0.1:${r.remotePort} → Mac 127.0.0.1:${r.localPort}',
      fix: './bridge relay setup --hostname <h> --ssh-host <vps>',
    ),
  );
  if (r.problem != null) return out;
  final key = File(r.identityFile);
  if (!key.existsSync()) {
    out.add(
      Check(
        'Relay key',
        false,
        '${r.identityFile} does not exist',
        fix: './bridge relay setup',
      ),
    );
  } else {
    final private = key.statSync().mode & 63 == 0;
    final inRepo = key.absolute.path.startsWith('$root/');
    out.add(
      Check(
        'Relay key',
        private && !inRepo,
        '${r.identityFile} (${private ? 'private' : 'readable by other users'}, ${inRepo ? 'INSIDE the repository' : 'outside the repository'}; contents not read)',
        fix: 'chmod 600 ${r.identityFile}',
      ),
    );
  }
  final kh = r.knownHosts(config.stateDir);
  final hostId = r.sshPort == 22 ? r.sshHost : '[${r.sshHost}]:${r.sshPort}';
  final pinned =
      File(kh).existsSync() &&
      Process.runSync('ssh-keygen', ['-F', hostId, '-f', kh]).exitCode == 0;
  out.add(
    Check(
      'VPS host key pinned',
      pinned,
      pinned ? kh : 'not pinned in $kh',
      fix: './bridge relay setup (copies it from ~/.ssh/known_hosts)',
    ),
  );
  try {
    final addrs = await (lookup ?? InternetAddress.lookup)(r.hostname);
    final ip = InternetAddress.tryParse(r.sshHost);
    final match = ip == null || addrs.any((a) => a.address == ip.address);
    out.add(
      Check(
        'Relay DNS',
        match,
        '${r.hostname} → ${addrs.map((a) => a.address).join(', ')}${match ? '' : ' (not ${r.sshHost})'}',
        fix:
            'At Porkbun: A record "${r.hostname.split('.').first}" → ${r.sshHost}',
      ),
    );
  } catch (_) {
    out.add(
      Check(
        'Relay DNS',
        false,
        '${r.hostname} does not resolve',
        fix:
            'At Porkbun: add A record "${r.hostname.split('.').first}" → ${r.sshHost} (TTL 600)',
      ),
    );
  }
  final st = _json(RelayManager.statePath(config.stateDir));
  if (st['state'] == 'blocked') {
    out.add(
      Check(
        'Relay connection',
        false,
        '${st['reason']}',
        fix: 'Fix it, then ./bridge restart',
      ),
    );
  } else if (st.isNotEmpty) {
    out.add(
      Check(
        'Relay connection',
        true,
        '${st['state']}${st['last_public_ok_at'] == null ? '' : '; last end-to-end success ${_ago(st['last_public_ok_at'])}'}',
        warning: st['state'] != 'established',
      ),
    );
  }
  return out;
}
