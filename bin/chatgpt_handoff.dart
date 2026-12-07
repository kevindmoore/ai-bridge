import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';

/// ChatGPT browser handoff: posts a short message to the user's regular
/// ChatGPT conversation in their own Chrome (macOS Accessibility) when the
/// bridge finishes an execution, then tracks from the bridge's records
/// what ChatGPT did. It never starts Claude Code; ChatGPT continues work
/// only through the bridge's tools and controls.
///
/// ```
/// chatgpt_handoff dry-run | test | rehearse                  rehearse the Bridge window (nothing sent)
/// chatgpt_handoff enable | disable | status                  the explicit switch
/// chatgpt_handoff agent                                      run the handoff agent (iTerm2)
/// chatgpt_handoff retry <event_id>                           re-deliver a never-sent handoff
/// ```
Future<void> main(List<String> argv) async {
  if (argv.isEmpty || argv.first.startsWith('--config')) _usage(code: 64);
  final root = File.fromUri(Platform.script).parent.parent.path;
  switch (argv.first) {
    case 'help' || '--help' || '-h':
      _usage(code: 0);
    case 'dry-run' || 'test':
      return _proof(argv, root);
    case 'url':
      return _url(argv, root);
    case 'cloud':
      return _cloud(argv, root);
    case 'task-instruction':
      final config = BridgeConfig.load(
        _option(argv, 'config') ?? '$root/config/bridge.json',
      );
      final project = _option(argv, 'project') ?? config.projects.first.id;
      return _say(
        argv.contains('--diagnostic')
            ? scheduledTaskDiagnostic(project)
            : scheduledTaskInstruction(project),
      );
    case 'calls':
      return _calls(argv, root);
    case 'rehearse':
      return _rehearse(argv, root);
    case 'enable' ||
        'disable' ||
        'status' ||
        'agent' ||
        'retry' ||
        'reconcile' ||
        'test-event':
      return _handoff(argv, root);
  }
  stderr.writeln(
    'Unknown chatgpt-handoff command "${argv.first}". Run '
    './bridge chatgpt-handoff help for its commands.',
  );
  exit(64);
}

/// The subcommands of `./bridge chatgpt-handoff` (the one list; shown by
/// `./bridge help` too). Help goes to stdout and exits 0; a missing
/// command exits 64.
Never _usage({required int code}) {
  (code == 0 ? stdout : stderr).writeln('''
./bridge chatgpt-handoff <command>   (ChatGPT browser handoff; --config path)
  url [https://chatgpt.com/c/<id>]   show or set the conversation handoffs go to
                                     (also: ./bridge url <url>)
  enable | disable | status          the handoff switch, agent, recent handoffs
  agent                              run the handoff agent (normally launchd)
  retry <event_id>                   deliver a handoff that was never sent
  reconcile <event_id> sent|not-sent resolve an uncertain handoff
  rehearse | dry-run | test [--wake] everything except typing and Send
  test-event [--project id]          a TEST handoff for the latest execution
  cloud [on|off]                     the scheduled-task fallback as observed
  task-instruction [--project id] [--diagnostic]
                                     paste-ready scheduled-task text
  calls [--since ISO-time] [--sessions]
                                     authenticated MCP calls with caller evidence
  help                               this list''');
  exit(code);
}

// ------------------------------------------------------------------ handoff

/// `rehearse`: the whole delivery path except typing and Send (find,
/// select, wait, every safety check, restore), with the session's display
/// state. Prints JSON; never posts anything.
Future<void> _rehearse(List<String> argv, String root) async {
  final config = BridgeConfig.load(
    _option(argv, 'config') ?? '$root/config/bridge.json',
  );
  final settings = HandoffSettings.fromJson(config.chatgptHandoff);
  if (settings == null) _fail('chatgpt_handoff is not configured.', 78);
  final chat = ChromeChat(
    helper: await _helper(root),
    conversationUrl: settings.conversationUrl,
    wakeDisplays: argv.contains('--wake') || settings.wakeDisplays,
  );
  final env = await chat.helperRun(['env']);
  final sw = Stopwatch()..start();
  final r = await chat.rehearse();
  _say(
    const JsonEncoder.withIndent('  ').convert({
      'at': DateTime.now().toUtc().toIso8601String(),
      'session': env,
      'ready': r.error == null,
      'error': r.error,
      'seconds': sw.elapsedMilliseconds / 1000,
      'checks': r.checks,
    }),
  );
}

/// `url`: shows the conversation handoffs go to, or changes it. The
/// running agent follows the config within seconds; nothing restarts.
Future<void> _url(List<String> argv, String root) async {
  final path = _option(argv, 'config') ?? '$root/config/bridge.json';
  final current =
      ((jsonDecode(File(path).readAsStringSync()) as Map)['chatgpt_handoff']
          as Map?)?['conversation_url'];
  final arg = argv.length > 1 && !argv[1].startsWith('--')
      ? argv[1].trim()
      : null;
  if (arg == null) {
    _say(
      current == null ? 'No ChatGPT conversation is configured.' : '$current',
    );
    return;
  }
  final String? old;
  try {
    old = updateConversationUrl(path, arg);
  } on ArgumentError catch (e) {
    stderr.writeln('${e.message} The configuration was not changed.');
    exit(64);
  }
  if (old == arg) {
    _say('Unchanged: $arg');
    return;
  }
  _say('Old: ${old ?? '(none)'}');
  _say('New: $arg');
  _say(
    'The running handoff agent switches within a few seconds (no restart). '
    'Handoffs not yet started go to the new conversation; ones already sent '
    'or possibly sent are never resent.',
  );
}

/// `cloud`: the scheduled-task fallback as the bridge has observed it, or
/// `cloud on|off` to record that the task was created (or removed) in
/// ChatGPT. Recording it never contacts ChatGPT; only checks that actually
/// reach the bridge make it "available".
Future<void> _cloud(List<String> argv, String root) async {
  final path = _option(argv, 'config') ?? '$root/config/bridge.json';
  final arg = argv.length > 1 && !argv[1].startsWith('--') ? argv[1] : null;
  if (arg != null && arg != 'on' && arg != 'off') _usage(code: 64);
  if (arg != null) {
    updateHandoffSetting(path, 'cloud_fallback_task', arg == 'on');
  }
  final config = BridgeConfig.load(path);
  final c = cloudFallbackFor(config.stateDir, config.chatgptHandoff);
  _say('Cloud fallback (ChatGPT scheduled task): ${c['status']}');
  _say('  ${c['reason']}');
  _say(
    '  Checks received: ${c['checks']}'
    '${c['last_check_at'] == null ? '' : ', last ${c['last_check_at']}'}'
    '${c['last_review_at'] == null ? '' : '; last review it recorded ${c['last_review_at']}'}',
  );
  if (arg == 'on' && c['status'] == 'configured_unverified') {
    _say(
      '  Paste the text from ./bridge chatgpt-handoff task-instruction into a '
      'scheduled task in the orchestrating conversation (hourly). It becomes '
      '"available" only when its checks actually reach the bridge.',
    );
  }
}

/// `calls`: the authenticated MCP traffic the bridge actually received,
/// with the caller evidence the HTTP layer recorded (OAuth client, user
/// agent, route, header names): what a scheduled task's run left behind.
Future<void> _calls(List<String> argv, String root) async {
  final config = BridgeConfig.load(
    _option(argv, 'config') ?? '$root/config/bridge.json',
  );
  final since = _option(argv, 'since') ?? '';
  final f = File('${config.stateDir}/logs/mcp_calls.jsonl');
  if (!f.existsSync()) {
    _say('No authenticated MCP call recorded yet (logs/mcp_calls.jsonl).');
    return;
  }
  final sessions = argv.contains('--sessions');
  // Per anonymized ChatGPT session: first and last call, tools, projects.
  final seen = <String, Map<String, Object?>>{};
  for (final line in f.readAsLinesSync()) {
    final Map<String, Object?> e;
    try {
      e = (jsonDecode(line) as Map).cast<String, Object?>();
    } catch (_) {
      continue;
    }
    final sid = '${(e['caller'] as Map?)?['openai_session'] ?? '-'}';
    final x = seen.putIfAbsent(
      sid,
      () => {'first': e['at'], 'tools': <String>{}, 'projects': <String>{}},
    );
    x['last'] = e['at'];
    if (e['tool'] != null) (x['tools'] as Set).add('${e['tool']}');
    if (e['project'] != null) (x['projects'] as Set).add('${e['project']}');
    if ('${e['at']}'.compareTo(since) < 0 || sessions) continue;
    final c = (e['caller'] as Map?) ?? const {};
    _say(
      '${e['at']}  ${e['kind']}'
      '${e['tool'] == null ? '' : ' ${e['tool']}'}'
      '${e['client'] == null ? '' : ' client="${e['client']}"'}'
      '${e['project'] == null ? '' : ' project=${e['project']}'}'
      '${e['outcome'] == null ? '' : ' ${e['outcome']}'}'
      '  via=${c['via']} auth=${c['authenticated']} ua="${c['user_agent']}"'
      ' session=${c['openai_session'] ?? '-'}'
      '  headers=${(c['headers'] as List?)?.join(',')}',
    );
  }
  if (!sessions) return;
  _say(
    'ChatGPT sessions (anonymized x-openai-session hash; "-" = local or '
    'no header). New since ${since.isEmpty ? 'the start of the audit' : since}'
    ' are marked NEW:',
  );
  for (final e in seen.entries) {
    if ('${e.value['last']}'.compareTo(since) < 0) continue;
    final isNew = '${e.value['first']}'.compareTo(since) >= 0;
    _say(
      '  ${e.key}${isNew ? '  NEW' : ''}  first ${e.value['first']}  last '
      '${e.value['last']}  tools ${(e.value['tools'] as Set).join(',')}  '
      'projects ${(e.value['projects'] as Set).join(',')}',
    );
  }
}

Future<void> _handoff(List<String> argv, String root) async {
  final config = BridgeConfig.load(
    _option(argv, 'config') ?? '$root/config/bridge.json',
  );
  final HandoffSettings? settings;
  try {
    settings = HandoffSettings.fromJson(config.chatgptHandoff);
  } on ArgumentError catch (e) {
    _fail('${e.message}', 78);
  }
  final state = config.stateDir;
  final controlPath = '$state/chatgpt_handoff/control.json';
  switch (argv.first) {
    case 'status':
      final c = ChatgptHandoffAgent.readJson(controlPath);
      final agent = ChatgptHandoffAgent.readJson(
        '$state/chatgpt_handoff/agent.json',
      );
      final beat = DateTime.tryParse('${agent['heartbeat_at']}');
      _say(
        'Configured: ${settings == null ? 'no (chatgpt_handoff missing in the config)' : settings.conversationUrl}',
      );
      _say(
        'Enabled: ${c['enabled'] == true ? 'yes, persistently since ${c['enabled_at']} (${c['delivered'] ?? 0} handoffs delivered in total)' : 'no${c['disabled_reason'] == null ? '' : ' (${c['disabled_reason']})'}'}',
      );
      _say(
        'Agent: ${beat != null && DateTime.now().toUtc().difference(beat).inMinutes < 3 ? 'running (pid ${agent['pid']})' : 'not running'}',
      );
      final local = agent['local'] as Map?;
      if (local != null) {
        _say(
          'Local handoff: ${local['available'] == true ? 'available' : 'unavailable (${local['reason']}; handoffs wait)'}',
        );
      }
      final cloud = cloudFallbackFor(state, config.chatgptHandoff);
      _say('Cloud fallback: ${cloud['status']} (${cloud['reason']})');
      final dir = Directory('$state/chatgpt_handoff/handoffs');
      final recs = dir.existsSync()
          ? [
              for (final f in dir.listSync().whereType<File>())
                ChatgptHandoffAgent.readJson(f.path),
            ]
          : <Map<String, Object?>>[];
      recs.sort((a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'));
      for (final r in recs.take(10)) {
        _say(
          '  ${r['event_id']}  ${r['state']}'
          '${r['submitted_at'] == null ? '' : '  delivered ${r['submitted_at']}'}'
          '${(r['review'] as Map?) == null ? '' : '  review ${(r['review'] as Map)['status']}'}'
          '${r['next_execution_id'] == null ? '' : '  → ${r['next_execution_id']}'}'
          '  ${r['reason'] ?? r['blocked_reason'] ?? r['error'] ?? ''}',
        );
      }
      return;
    case 'enable':
      if (settings == null) {
        _fail(
          'Add "chatgpt_handoff": {"conversation_url": "https://chatgpt.com/c/<id>"} '
          'to the config first.',
          78,
        );
      }
      final c = ChatgptHandoffAgent.enable(state, settings, by: 'local CLI');
      _say(
        'ChatGPT handoff ENABLED (since ${c['enabled_at']}). It stays on '
        'across restarts until you disable it. Every Claude Code completion '
        'from now on gets one handoff to ${settings.conversationUrl} while '
        'the agent runs:\n'
        '  ./bridge chatgpt-handoff agent   (in iTerm2, which has Accessibility)\n'
        'Disable at any time with ./bridge chatgpt-handoff disable.',
      );
      return;
    case 'disable':
      ChatgptHandoffAgent.disable(state, reason: 'Disabled by the user.');
      _say('ChatGPT handoff DISABLED. No further handoffs are delivered.');
      return;
    case 'test-event':
      // A synthetic completion event (marked test) for the project's latest
      // finished execution: the handoff asks ChatGPT to review only.
      final project = _option(argv, 'project') ?? config.projects.first.id;
      final dir = Directory('$state/executions');
      final finished =
          [
                for (final d in dir.listSync().whereType<Directory>())
                  ChatgptHandoffAgent.readJson('${d.path}/meta.json'),
              ]
              .where(
                (m) =>
                    m['project_id'] == project &&
                    const {
                      'completed',
                      'failed',
                      'cancelled',
                    }.contains(m['state']) &&
                    File(
                      '$state/executions/${m['id']}/completion.json',
                    ).existsSync(),
              )
              .toList()
            ..sort(
              (a, b) => '${b['created_at']}'.compareTo('${a['created_at']}'),
            );
      if (finished.isEmpty) _fail('No finished execution of $project.', 1);
      final exec = '${finished.first['id']}';
      final id = 'evt-test-${DateTime.now().toUtc().millisecondsSinceEpoch}';
      final now = DateTime.now().toUtc().toIso8601String();
      ChatgptHandoffAgent.writeJson('$state/completion_events/$id.json', {
        'event_id': id,
        'execution_id': exec,
        'project_id': project,
        'state': 'published',
        'test': true,
        'created_at': now,
        'attempts': 0,
        'channel': 'local',
        'published': {'channel': 'local (synthetic test event)', 'at': now},
      });
      _say(
        'Synthetic test event $id for $exec written. A running, enabled agent '
        'hands it to ChatGPT as a TEST (review only; do not start any task).',
      );
      return;
  }
  if (argv.first == 'reconcile') {
    if (settings == null) _fail('chatgpt_handoff is not configured.', 78);
    final id = argv.length > 1 ? argv[1] : null;
    final answer = argv.length > 2 ? argv[2] : null;
    if (id == null || (answer != 'sent' && answer != 'not-sent')) {
      _fail('reconcile <event_id> sent|not-sent', 64);
    }
    final before = ChatgptHandoffAgent.readJson(
      '$state/chatgpt_handoff/handoffs/$id.json',
    );
    if (before['state'] != 'uncertain') {
      _fail(
        'Handoff $id is ${before['state'] ?? 'unknown'}; only an uncertain '
        'handoff needs your answer.',
        1,
      );
    }
    final owner = AgentLock(state).owner();
    if (owner != null) {
      File(ChatgptHandoffAgent.requestPath(state, id, answer!))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(DateTime.now().toUtc().toIso8601String());
      _say(
        'Told the running handoff agent (pid $owner): $id was $answer. '
        'See ./bridge chatgpt-handoff status.',
      );
      return;
    }
    final agent = ChatgptHandoffAgent(
      state,
      settings: settings,
      channel: ChromeChat(
        helper: await _helper(root),
        conversationUrl: settings.conversationUrl,
        stateDir: state,
      ),
      log: _stamp,
    );
    _say(
      const JsonEncoder.withIndent(
        '  ',
      ).convert(await agent.reconcile(id, answer == 'sent')),
    );
    return;
  }
  if (argv.first == 'retry') {
    if (settings == null) _fail('chatgpt_handoff is not configured.', 78);
    final id = argv.length > 1 ? argv[1] : null;
    if (id == null) _fail('retry <event_id>', 64);
    final before = ChatgptHandoffAgent.readJson(
      '$state/chatgpt_handoff/handoffs/$id.json',
    );
    if (before.isEmpty) _fail('No handoff $id.', 1);
    if (before['submitted'] == true || before['state'] == 'uncertain') {
      _fail(
        'Handoff $id was already submitted or may have been '
        '(${before['state']}); it is never sent again automatically. For an '
        'uncertain one, check the conversation, then run '
        './bridge chatgpt-handoff reconcile $id sent|not-sent.',
        1,
      );
    }
    final owner = AgentLock(state).owner();
    if (owner != null) {
      // The running agent delivers it (its permissions, its lock).
      File(ChatgptHandoffAgent.requestPath(state, id))
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(DateTime.now().toUtc().toIso8601String());
      _say('Asked the running handoff agent (pid $owner) to retry $id…');
      for (var i = 0; i < 120; i++) {
        await Future<void>.delayed(const Duration(seconds: 1));
        final r = ChatgptHandoffAgent.readJson(
          '$state/chatgpt_handoff/handoffs/$id.json',
        );
        final busy =
            const {'pending', 'delivering'}.contains(r['state']) ||
            File(ChatgptHandoffAgent.requestPath(state, id)).existsSync();
        if (!busy && r['retried_at'] != before['retried_at']) {
          _say(
            const JsonEncoder.withIndent('  ').convert({
              for (final e in r.entries)
                if (e.key != 'checks') e.key: e.value,
            }),
          );
          return;
        }
      }
      _say(
        'The agent has not finished the retry yet; see ./bridge chatgpt-handoff status.',
      );
      return;
    }
    final agent = ChatgptHandoffAgent(
      state,
      settings: settings,
      channel: ChromeChat(
        helper: await _helper(root),
        conversationUrl: settings.conversationUrl,
        stateDir: state,
      ),
      log: _stamp,
    );
    _say(const JsonEncoder.withIndent('  ').convert(await agent.retry(id)));
    return;
  }
  await _agent(
    config,
    settings,
    root,
    File(_option(argv, 'config') ?? '$root/config/bridge.json').absolute.path,
  );
}

/// The handoff agent: in a terminal (`./bridge chatgpt-handoff agent`) or
/// as the background service `./bridge up` installs (BRIDGE_SERVICE set by
/// launchd). As a service it never exits non-zero for a problem a restart
/// cannot fix (missing permission or configuration), so launchd does not
/// loop; the reason is recorded for `./bridge status` and `doctor`.
Future<void> _agent(
  BridgeConfig config,
  HandoffSettings? settings,
  String root,
  String configPath,
) async {
  final state = config.stateDir;
  final service = Platform.environment['BRIDGE_SERVICE'] == agentService;
  final done = Completer<void>();
  void finish(ProcessSignal _) {
    if (!done.isCompleted) done.complete();
  }

  ProcessSignal.sigint.watch().listen(finish);
  ProcessSignal.sigterm.watch().listen(finish);
  final guard = service
      ? ServiceGuard(
          state,
          agentService,
          settings: ServiceSettings.fromJson(config.services),
          sleep: (d) => Future.any([Future<void>.delayed(d), done.future]),
        )
      : null;
  if (guard != null) {
    rotateLog('${logsDir(state)}/$agentService.log');
    if (await guard.begin() != null) exit(0);
    if (done.isCompleted) {
      guard.stopped('stopped during restart backoff');
      exit(0);
    }
  }
  Never stop(String message, int code) {
    if (guard == null) _fail(message, code);
    guard.blocked(message);
    _stamp('STOPPED: $message');
    exit(0);
  }

  if (settings == null) {
    stop(
      'chatgpt_handoff is not configured (add "chatgpt_handoff": '
      '{"conversation_url": "https://chatgpt.com/c/<id>"} to the config).',
      78,
    );
  }
  final controlPath = '$state/chatgpt_handoff/control.json';
  if (guard == null &&
      ChatgptHandoffAgent.readJson(controlPath)['enabled'] != true) {
    _fail(
      'ChatGPT handoff is disabled. Enable it with ./bridge chatgpt-handoff enable.',
      1,
    );
  }

  final checks = <String, Object?>{
    'conversation_url': settings.conversationUrl,
    'checked_at': DateTime.now().toUtc().toIso8601String(),
  };
  final outbox = Platform.environment['CHATGPT_HANDOFF_TEST_OUTBOX'];
  final ChatChannel channel;
  ChromeChat? chat;
  if (outbox != null) {
    // Tests only: messages go to a file instead of Chrome.
    channel = _Outbox(outbox);
    checks['channel'] = 'test outbox';
  } else {
    chat = ChromeChat(
      helper: await _helper(root),
      conversationUrl: settings.conversationUrl,
      stateDir: state,
      wakeDisplays: settings.wakeDisplays,
    );
    channel = chat;
    var trusted = (await chat.helperRun(['trusted']))['trusted'] == true;
    if (!trusted && guard == null) {
      _fail(
        'Accessibility permission is missing for the app running the agent. '
        'Run it from iTerm2 (System Settings → Privacy & Security → '
        'Accessibility).',
        3,
      );
    }
    if (!trusted && guard != null) {
      // macOS shows its own dialog listing the launcher under
      // Accessibility; the user decides there. Nothing is bypassed. The
      // agent waits (re-checking every 30 s) instead of restarting.
      trusted =
          (await chat.helperRun(['trusted', '--prompt']))['trusted'] == true;
      while (!trusted) {
        checks['accessibility'] = false;
        guard.blocked(
          'Accessibility is not granted to $root/build/bridge_launcher, the '
          'program launchd runs for the handoff agent. Switch it on in System '
          'Settings → Privacy & Security → Accessibility (use + to add it if '
          'it is not listed); the agent continues by itself within 30 s.',
          extra: {'checks': checks},
        );
        await Future.any([
          done.future,
          Future<void>.delayed(const Duration(seconds: 30)),
        ]);
        if (done.isCompleted) {
          guard.stopped('stopped while waiting for Accessibility');
          exit(0);
        }
        trusted = (await chat.helperRun(['trusted']))['trusted'] == true;
      }
    }
    checks['accessibility'] = true;
  }

  // Exactly one agent owns the event loop; a second one waits.
  final lock = AgentLock(state);
  while (!lock.acquire()) {
    final owner = lock.owner();
    if (guard == null) {
      _fail(
        'Another handoff agent (pid $owner) is already running; only one may '
        'deliver handoffs. Stop it first (./bridge down stops both).',
        1,
      );
    }
    guard.standby('another handoff agent (pid $owner) owns the event loop');
    await Future.any([
      done.future,
      Future<void>.delayed(const Duration(seconds: 15)),
    ]);
    if (done.isCompleted) {
      guard.stopped('stopped while on standby');
      exit(0);
    }
  }

  // Chrome and the conversation tab may come later: reported, not fatal.
  if (chat != null) {
    final chrome = await chat.chromePid();
    checks['chrome_running'] = chrome != null;
    if (chrome != null) {
      final problem = await chat.automationProblem(chrome);
      checks['chrome_automation'] = problem ?? 'ok';
      if (problem == null) {
        // The Bridge window is made when a handoff needs it.
        final w = chat.managed.read();
        checks['bridge_window'] = w['window_id'] == null
            ? 'none yet (made on the first handoff)'
            : 'window ${w['window_id']} (${w['last_resolved']})';
      }
    }
  }
  // Reported only: the agent does not depend on the server running.
  checks['bridge_server_healthy'] = await _serverHealthy(config);
  guard?.running({'checks': checks});

  final agent = ChatgptHandoffAgent(
    state,
    settings: settings,
    channel: channel,
    log: _stamp,
    notify: config.notifyMacos
        ? (title, message) => macNotification(title, message, null)
        : null,
  );
  final c = ChatgptHandoffAgent.readJson(controlPath);
  _stamp(
    'Handoff agent running for ${settings.conversationUrl} '
    '(${c['enabled'] == true ? 'enabled since ${c['enabled_at']}; ${c['delivered'] ?? 0} delivered so far' : 'handoff is DISABLED: idle until ./bridge chatgpt-handoff enable'})'
    '${guard == null ? '. Ctrl-C to stop.' : ' as a background service.'}',
  );
  await agent.start();
  agent.watchConfig(configPath);
  final rotate = guard == null
      ? null
      : Timer.periodic(
          const Duration(hours: 1),
          (_) => rotateLog('${logsDir(state)}/$agentService.log'),
        );
  await done.future;
  rotate?.cancel();
  await agent.stop();
  lock.release();
  guard?.stopped('SIGTERM (./bridge down or restart)');
  _stamp('Handoff agent stopped.');
  exit(0);
}

/// One look at the server's health, for the startup report. The agent
/// never waits for the server: it only reads the bridge's state files and
/// reacts when they change.
Future<bool> _serverHealthy(BridgeConfig config) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req = await client.getUrl(
      Uri.parse('http://127.0.0.1:${config.port}/healthz'),
    );
    return (await req.close()).statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// Tests only (CHATGPT_HANDOFF_TEST_OUTBOX): appends each message to a
/// file and reports it submitted and confirmed.
class _Outbox implements ChatChannel {
  _Outbox(this.path);
  final String path;

  @override
  Future<DeliveryResult> deliver(
    String message,
    String marker,
    String projectId,
  ) async {
    File(path).writeAsStringSync('$message\n', mode: FileMode.append);
    return DeliveryResult(submitted: true, confirmed: true);
  }
}

void _stamp(String m) =>
    _say('${DateTime.now().toIso8601String().substring(0, 19)}  $m');

// ---------------------------------------------------- proof of concept

/// `dry-run` and `test` (the original proof of concept, which used the
/// user's own conversation tab) now only rehearse the Bridge window:
/// everything a delivery does except typing and Send. Nothing is posted;
/// a real check of the whole path is `test-event` or the self-test project.
Future<void> _proof(List<String> argv, String root) async {
  _say(
    '${argv.first} now rehearses the Bridge-managed ChatGPT window (your own '
    'tabs are never used); nothing is posted. For a full check use '
    './bridge chatgpt-handoff test-event or the bridge-selftest project.',
  );
  await _rehearse(argv, root);
}

Future<String> _helper(String root) async {
  final src = File('$root/tool/chatgpt_handoff/ax_helper.swift');
  final bin = File('$root/build/ax_helper');
  if (!bin.existsSync() ||
      bin.lastModifiedSync().isBefore(src.lastModifiedSync())) {
    _say('Compiling the accessibility helper…');
    Directory('$root/build').createSync(recursive: true);
    final r = await Process.run('xcrun', [
      'swiftc',
      '-O',
      src.path,
      '-o',
      bin.path,
    ]);
    if (r.exitCode != 0) _fail('Could not compile the helper: ${r.stderr}', 5);
  }
  return bin.path;
}

void _say(String s) => stdout.writeln(s);

Never _fail(String message, int code) {
  stdout.writeln('STOPPED: $message');
  exit(code);
}

String? _option(List<String> args, String name) {
  final i = args.indexOf('--$name');
  return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
}
