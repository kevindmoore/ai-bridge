import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/src/review/stopping_points.dart';
import 'package:ai_bridge/src/review/saved_proposals.dart';
import 'package:ai_bridge/src/review/transition_events.dart';
import 'package:ai_bridge/src/state_lock.dart';
import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/security/redact.dart';

const _usage = '''
ChatGPT ↔ Claude Code MCP bridge

Usage: ./bridge <command> [options]   (./bridge help lists every command)

Commands:
  up               Start the bridge server and the ChatGPT handoff agent as
                   background services (launchd; no terminal window). Safe to
                   repeat: never starts duplicates.
  down             Stop both services (Claude Code tasks keep running; state is
                   kept). They stay stopped, also after login, until up.
                   [--keep-tunnel] leaves the tunnel (and its URL) running.
  restart          Restart both services; the tunnel URL is kept.
                   [--server] restarts only the server (the agent keeps
                   running; a handoff in progress is not interrupted).
                   [--agent] restarts only the handoff agent.
  status           The whole system: server, MCP, tunnel, handoff agent,
                   handoff and autonomy switches, executions, handoffs, reviews,
                   and what to fix. [--quick] skips the public tunnel probe.
  doctor           Diagnose configuration, binaries, launchd jobs, permissions
                   and duplicates.
  logs             Recent lines of the service, server, agent and tunnel logs.
                   [--follow] [--lines N] [services|server|agent|tunnel|relay|bridge]
  relay            Fixed public URL through your own VPS (SSH reverse tunnel +
                   Caddy): status | setup --hostname h --ssh-host ip
                   [--ssh-user bridge-relay] [--remote-port 18787] | verify |
                   use ssh_vps|none. setup changes nothing on the VPS or DNS.
  tunnel           The public tunnel: status | setup --hostname h [--name n]
                   [--run] | verify | use named|quick | retire-quick.
                   A named tunnel keeps one fixed URL across restarts.
  serve            Run the bridge in the foreground (and the configured tunnel).
  set-passphrase   Set the owner passphrase used to approve ChatGPT (OAuth).
  issue-token      Print a short-lived access token for local testing.
                   [--minutes N] (default 60)
  revoke-all       Revoke every OAuth client and token (forces ChatGPT to reconnect).
  unlock           End the passphrase lockout (5 wrong passphrases lock the
                   approval page and remote dashboard sign-in for 15 minutes)
                   and the client registration rate limit, also in the running
                   bridge. Local only; restarts nothing.
  submit           Fallback for read-only ChatGPT plans: read an assignment from
                   stdin and start it through the running bridge.
                   --project id [--session new] [--allow-repeat]
  result           Print a task result. [--execution id] [--project id] [--wait N]
  stop             Stop a running bridge (Claude Code tasks keep running and
                   are re-adopted on the next start). [--stop-tasks] stops them too.
                   [--keep-tunnel] leaves the tunnel (and its URL) running.
  verify-auth      Check that Claude Code would run on the claude.ai
                   subscription (no API key) for each project; launches nothing.
  monitor          Open the local dashboard, http://127.0.0.1:<port>/monitor
                   (permanent; no login). [--print-url] prints it instead.
                   [--exec id] opens that execution.
  handoff          Print what ChatGPT's next handoff check would see, and when
                   a scheduled task last checked. [--project id]
  review           Print the review summary ChatGPT sees for an execution.
                   [--execution id] [--project id]
  batch            Approve or inspect a multi-cycle batch (never started by MCP):
                     batch start --project id [--cycles 3] [--cycle-minutes 90]
                     batch status [--project id]
                     batch end --project id
  events           Owner recovery: retry --project id --event evt-…
                   --subscription sub_… (same event, no task restart).
                   audit --project id [--from ISO] [--to ISO] [--json]:
                   read-only delivery audit of every published event.
  github          Completion events on GitHub (github_events in the config):
                     github check | status | retry <event_id> | test-event
  automation       The user's controls (also on the dashboard):
                     automation status|pause|stop|resume --project id
                   pause: nothing new starts; stop: also cancels the running
                   task; resume: re-enables work and starts nothing.
  review reconcile-approval --project id --proposal id --authorization id
    [--apply --preview-identity hash --audit-id id]
  review explain-evidence --execution id --kind k --event ev_N [--step s]
                   [--replacement ev_M --artifact path | --baseline path |
                   --support-event ev,ev --support-artifact path,path] --reason text [--apply]
                   audited explanation of ONE recorded problem (preview unless --apply)
  review reconcile-evidence --execution id   preview derived evidence repair
    [--apply --preview-identity hash --reconciliation-id id --reason text
     --record-rejected-hypothesis id --candidate-disposition reverted|isolated]
  review amend-architecture-hold --execution id --expected-review-at time
                   --expected-review-identity sha --expected-generation n
                   --amendment-id id --reason text (audited docs-only amendment)
  decisions        User decisions that reviews required, with their lifecycle
                   (pending, authorized, executing, completed, failed,
                   cancelled, superseded); the review itself never changes:
                     decisions status [--project id]
                     decisions decide --project id --id dec-… --request "<words>"
                     | cancel --id … [--reason …]
                     decisions cover --project id --id dec-… --category c
                       --reason "…"  (a routine development operation the
                       owner authorized permanently)
                     decisions close --project id --id dec-… [--confirm V]
                       [--reason "…"] | close-all --project id [--confirm V]
                       (no longer needed: lists what would close, then closes
                       exactly that with --confirm; the record is kept)
                     decisions backfill-state --project id [--dry-run]
                       (stored state of owner-authorized decisions: state and
                       reason text only, idempotent)
                     decisions authorize --project id --operations a,b
                       --scope "…" --request "<owner's words>"
                       (the owner's approval of the planned assignment's
                       protected work, exactly)
                     | revoke-authorization --id auth-… --request "<words>"
                     | authorizations [--project id]
  milestones       Engineering milestones of an execution (dashboard progress):
                     milestones show --execution <id>
                     milestones register --execution <id> --file m.json [--replace]
  autonomy         Persistent autonomous development (disabled by default;
                   enabled here or by the local owner in Monitor, never over MCP):
                     autonomy status [--project id]
                     autonomy enable --project id [--max-task-minutes N]
                     [--objective text --scope text --from-execution id]
                     autonomy disable --project id
                   Enabled: after each execution ChatGPT reviewed and
                   accepted, it may start exactly one successor, with no
                   recurring approval, until you disable, pause or stop.
$supervisorUsage
  notify-test      Send a test completion notification (macOS).
  check            Validate the config and print the registered projects.

Options:
  --config path    Config file (default: config/bridge.json next to this tool).
  --public-url URL Override public_url (the tunnel's https origin).
''';

Future<void> main(List<String> argv) async {
  final args = _Args(argv);
  if (args.command == null || args.command == 'help' || args.flag('help')) {
    stdout.write(_usage);
    exit(args.command == null ? 64 : 0);
  }
  BridgeConfig config;
  try {
    config = BridgeConfig.load(args.option('config') ?? _defaultConfigPath());
    final override = args.option('public-url');
    if (override != null) {
      config = BridgeConfig.fromJson({
        ...jsonDecode(
              File(
                args.option('config') ?? _defaultConfigPath(),
              ).readAsStringSync(),
            )
            as Map<String, dynamic>,
        'public_url': override,
      });
    }
  } on ConfigException catch (e) {
    stderr.writeln(e.message);
    exit(78);
  }
  Directory(config.stateDir).createSync(recursive: true);
  Process.runSync('chmod', ['700', config.stateDir]);
  final passphrase = OwnerPassphrase(
    '${config.stateDir}/owner_passphrase.json',
  );
  OAuthServer oauth() => OAuthServer(
    storePath: '${config.stateDir}/oauth_store.json',
    passphrase: passphrase,
    allowedRedirectPrefixes: config.allowedRedirectPrefixes,
  );

  switch (args.command) {
    case 'serve':
      await _serve(
        config,
        passphrase,
        config.authMode == AuthMode.oauth ? oauth() : null,
        configPath: _configPath(args),
      );
    case 'set-passphrase':
      _setPassphrase(passphrase);
    case 'issue-token':
      final minutes = int.tryParse(args.option('minutes') ?? '60') ?? 60;
      stdout.writeln(oauth().issueLocalToken(Duration(minutes: minutes)));
      stderr.writeln('Token valid for $minutes minutes. Keep it private.');
    case 'revoke-all':
      oauth().revokeAll();
      stdout.writeln('All OAuth clients and tokens revoked.');
    case 'unlock':
      oauth().unlock();
      stdout.writeln(
        'Passphrase lockout and client registration limit cleared. The '
        'running bridge applies it at the next attempt; nothing was '
        'restarted.',
      );
    case 'submit':
      final assignment = await stdin.transform(utf8.decoder).join();
      exit(
        await _callLocal(config, oauth, 'run_claude_task', {
          'project': ?args.option('project'),
          'assignment': assignment,
          'session': args.option('session') ?? 'continue',
          'allow_repeat': args.flag('allow-repeat'),
        }),
      );
    case 'result':
      exit(
        await _callLocal(config, oauth, 'get_task_result', {
          'execution_id': ?args.option('execution'),
          'project': ?args.option('project'),
          'wait_seconds': int.tryParse(args.option('wait') ?? '0') ?? 0,
        }),
      );
    case 'status':
      final st = await SystemStatus.collect(
        config,
        launchd: _launchd(config, args),
        probePublic: !args.flag('quick'),
      );
      stdout.write(st.render());
      exit(st.exitCode);
    case 'up':
      exit(await _up(config, args));
    case 'down':
      exit(await _down(config, args));
    case 'restart':
      exit(await _restart(config, args));
    case 'services-loaded':
      // For ./bridge restart: 0 when the server runs as a launchd service.
      exit(_launchd(config, args).state(serverService).loaded ? 0 : 1);
    case 'doctor':
      exit(await _doctor(config, args));
    case 'logs':
      exit(await _logs(config, args));
    case 'tunnel':
      exit(await _tunnel(config, args));
    case 'relay':
      exit(await _relayCli(config, args));
    case 'stop':
      exit(
        await _stop(
          config,
          stopTasks: args.flag('stop-tasks'),
          keepTunnel: args.flag('keep-tunnel'),
        ),
      );
    case 'verify-auth':
      final manager = ExecutionManager(config);
      var allOk = true;
      for (final p in config.activeProjects) {
        final v = await manager.preflight(p.id);
        allOk &= v.ok;
        stdout.writeln('${p.id}: ${v.ok ? 'OK' : 'REFUSED'} — ${v.reason}');
      }
      manager.dispose();
      exit(allOk ? 0 : 1);
    case 'monitor':
      exit(
        await _openMonitor(
          config,
          printOnly: args.flag('print-url'),
          execution: args.option('exec'),
        ),
      );
    case 'review':
      if (args.positional.length > 1 &&
          args.positional[1] == 'reconcile-approval') {
        exit(
          await _callLocal(config, oauth, 'reconcile_approval_authorization', {
            'project': args.option('project'),
            'proposal_id': args.option('proposal'),
            'authorization_id': args.option('authorization'),
            'apply': args.flag('apply'),
            'preview_identity': args.option('preview-identity'),
            'audit_id': args.option('audit-id'),
          }),
        );
      }
      if (args.positional.length > 1 &&
          args.positional[1] == 'explain-evidence') {
        exit(
          await _callLocal(config, oauth, 'explain_evidence', {
            'execution_id': args.option('execution'),
            'kind': args.option('kind'),
            'target': {
              'event_id': args.option('event'),
              if (args.option('step') != null) 'step': args.option('step'),
            },
            if (args.option('replacement') != null)
              'replacement': {'event_id': args.option('replacement')},
            if (args.option('artifact') != null)
              'artifact': {'path': args.option('artifact')},
            if (args.option('baseline') != null)
              'baseline': {'path': args.option('baseline')},
            if (args.option('support-event') != null)
              'supporting_event_ids': args.option('support-event')!.split(','),
            if (args.option('support-artifact') != null)
              'supporting_artifacts': [
                for (final a in args.option('support-artifact')!.split(','))
                  <String, Object?>{'path': a},
              ],
            'reason': args.option('reason'),
            'apply': args.flag('apply'),
          }),
        );
      }
      if (args.positional.length > 1 &&
          args.positional[1] == 'reconcile-evidence') {
        exit(
          await _callLocal(config, oauth, 'reconcile_execution_evidence', {
            'execution_id': args.option('execution'),
            'apply': args.flag('apply'),
            'preview_identity': args.option('preview-identity'),
            'reconciliation_id': args.option('reconciliation-id'),
            'reason': args.option('reason'),
            if (args.option('record-rejected-hypothesis') != null)
              'record_rejected_experiment': {
                'hypothesis_id': args.option('record-rejected-hypothesis'),
                'candidate_disposition': args.option('candidate-disposition'),
              },
          }),
        );
      }
      if (args.positional.length > 1 &&
          args.positional[1] == 'amend-architecture-hold') {
        exit(
          await _callLocal(config, oauth, 'amend_review_architecture_hold', {
            'execution_id': args.option('execution'),
            'expected_review_at': args.option('expected-review-at'),
            'expected_review_identity': args.option('expected-review-identity'),
            'expected_generation': int.tryParse(
              args.option('expected-generation') ?? '',
            ),
            'amendment_id': args.option('amendment-id'),
            'reason': args.option('reason'),
          }),
        );
      }
      exit(
        await _callLocal(config, oauth, 'get_execution_summary', {
          'execution_id': ?args.option('execution'),
          'project': ?args.option('project'),
        }),
      );
    case 'handoff':
      exit(
        await _callLocal(config, oauth, 'get_pending_handoff', {
          'project': ?args.option('project'),
          'source': 'local_cli',
        }),
      );
    case 'batch':
      exit(_batch(config, args));
    case 'automation':
      exit(await _automation(config, oauth, args));
    case 'autonomy':
      exit(_autonomy(config, args));
    case 'decisions':
      exit(_decisions(config, args));
    case 'milestones':
      exit(_milestones(config, args));
    case 'saved-proposal':
      exit(_savedProposal(config, args));
    case 'events':
      exit(args.positional.length > 1 && args.positional[1] == 'audit'
          ? _auditMcpEvents(config, args)
          : await _retryMcpEvent(config, args));
    case 'github':
      exit(await _github(config, args));
    case 'supervisor' || 'supervise':
      exit(
        await runSupervisorCommand(
          args.command!,
          args.positional.skip(1).toList(),
          configPath: _configPath(args),
          repoRoot: _root(),
          flags: {
            if (args.flag('stop')) 'stop',
            if (args.flag('wait')) 'wait',
          },
          interactive: stdin.hasTerminal,
        ),
      );
    case 'notify-test':
      try {
        final channel = await macNotification(
          'AI Bridge',
          'Test notification: completion notifications work.',
          null,
        );
        stdout.writeln('Sent via $channel.');
        if (!config.notifyMacos) {
          stdout.writeln(
            'Note: completion notifications are off; set '
            '"notifications": {"macos": true} in the config to enable them.',
          );
        }
      } catch (e) {
        stderr.writeln('Could not send a notification: $e');
        exit(1);
      }
    case 'check':
      stdout.writeln(
        'Config OK. Auth: ${config.authMode.name}; '
        'listening on ${config.host}:${config.port}; '
        'public URL: ${config.publicUrl ?? '(derived from tunnel headers)'}',
      );
      for (final p in config.projects) {
        stdout.writeln(
          '- ${p.id}: ${p.path} (status ${p.statusFile}, '
          'permission ${p.claude.permissionMode}, '
          '${p.claude.maxDurationMinutes} min limit)',
        );
      }
      if (config.authMode == AuthMode.oauth && !passphrase.isSet) {
        stdout.writeln('Owner passphrase NOT set: run set-passphrase.');
      }
    default:
      stderr.writeln(
        'Unknown command "${args.command}". Run ./bridge help for every '
        'command.',
      );
      exit(64);
  }
}

/// Held for the life of the serving process (see [_serve]).
StateLock? serverLock;

Future<void> _serve(
  BridgeConfig config,
  OwnerPassphrase passphrase,
  OAuthServer? oauth, {
  String? configPath,
}) async {
  // As the launchd background service (./bridge up): crash tracking,
  // standby while another server serves this state, and no restart loop
  // for problems a restart cannot fix.
  final service = Platform.environment['BRIDGE_SERVICE'] == serverService;
  var signalled = false;
  final early = [
    ProcessSignal.sigterm.watch().listen((_) => signalled = true),
    ProcessSignal.sigint.watch().listen((_) => signalled = true),
  ];
  final guard = service
      ? ServiceGuard(
          config.stateDir,
          serverService,
          settings: ServiceSettings.fromJson(config.services),
        )
      : null;
  Never blocked(String why, int code) {
    if (guard == null) {
      stderr.writeln(why);
      exit(code);
    }
    guard.blocked(why);
    exit(0);
  }

  if (guard != null) {
    rotateAllLogs(config.stateDir);
    if (await guard.begin() != null) exit(0);
  }
  if (oauth != null && !passphrase.isSet) {
    blocked(
      'No owner passphrase is set. Run ./bridge set-passphrase, then ./bridge up.',
      78,
    );
  }
  if (guard != null) {
    for (;;) {
      final other = _runningPid(config);
      if (other == null || other == pid) break;
      guard.standby(
        'another bridge server (pid $other) serves this state; this one '
        'takes over when it stops',
      );
      await Future<void>.delayed(const Duration(seconds: 5));
      if (signalled) {
        guard.stopped('stopped while on standby');
        exit(0);
      }
    }
    guard.running();
  }
  // Exclusive writer ownership of the execution, completion, review and event records: an OS lock held for the life of
  // this process (released by the kernel when it exits, however it exits). The pid file above is advisory and racy;
  // this is not. A second server on the same state waits (service) or refuses (foreground).
  for (var waited = 0; ; waited++) {
    serverLock = StateLock.tryAcquire('${config.stateDir}/server.lock');
    if (serverLock != null) break;
    if (guard == null) {
      stderr.writeln(
        'Another bridge server holds ${config.stateDir}/server.lock; refusing to run a second writer.',
      );
      exit(69);
    }
    if (waited == 0) {
      guard.standby(
        'another bridge server holds the state lock; this one takes over when it exits',
      );
    }
    await Future<void>.delayed(const Duration(seconds: 2));
    if (signalled) {
      guard.stopped('stopped while on standby');
      exit(0);
    }
  }
  for (final s in early) {
    await s.cancel();
  }
  if (signalled) {
    guard?.stopped('stopped during startup');
    exit(0);
  }
  final logFile = File('${config.stateDir}/bridge.log');
  logSink = logFile.openWrite(mode: FileMode.append);

  final executions = ExecutionManager(config);
  await executions.init();
  final tools = BridgeTools(config, executions);
  // MCP Events (protocol 2026-07-28): subscriptions from ChatGPT Work and
  // the durable outbox of execution.completed deliveries.
  final mcpSubscriptions = McpEventSubscriptions(
    config.stateDir,
    projectIds: () => [for (final p in config.activeProjects) p.id],
  );
  // The supervisor setting is re-read from the config file at every use, so
  // `./bridge supervisor <project> claude|chatgpt` applies live.
  Map<String, dynamic>? readRawConfig() {
    if (configPath == null) return null;
    try {
      return jsonDecode(File(configPath).readAsStringSync())
          as Map<String, dynamic>;
    } catch (_) {
      return null;
    }
  }

  bool claudeSupervises(String projectId) {
    final raw = readRawConfig();
    return raw != null && claudeSupervised(raw, projectId);
  }

  final mcpOutbox = McpEventOutbox(
    config.stateDir,
    subscriptions: mcpSubscriptions,
    lookup: executions.get,
    suppressed: claudeSupervises,
  );
  final subscriptionRegistry = SubscriptionRegistry(
    config.stateDir,
    subscriptions: mcpSubscriptions,
    outbox: mcpOutbox,
    projectIds: () => [for (final p in config.activeProjects) p.id],
  );
  late final BridgeHttpServer server;
  server = BridgeHttpServer(
    config: config,
    mcp: McpProtocol(tools, events: mcpSubscriptions),
    oauth: oauth,
  );
  final tunnel = TunnelManager(config);
  final relay = RelayManager(config, instance: server.instance);
  server.details = () => {'tunnel': tunnel.health(), 'relay': relay.health()};
  final activity = McpActivityLog('${config.stateDir}/mcp_activity.json')
    ..record('bridge_start', {'pid': pid});
  server.activity = activity;
  server.mcp.observer = activity.record;
  final monitor = MonitorService(
    executions,
    activity: activity,
    health: () => {
      'mcp': server.mcpHealth(),
      'auth': server.authStats.toJson(),
      'tunnel': tunnel.health(),
    },
  )..configPath = configPath;
  // Independent review: read-only evidence tools, exactly-once completion
  // records (review status, opt-in notifications) and approved batches.
  final review = ReviewService(monitor);
  final completions = CompletionStore(
    executions,
    facts: review.completionFacts,
    sender: config.notifyMacos ? macNotification : null,
    dashboardUrl: (e) => 'http://127.0.0.1:${server.port}/monitor#exec=${e.id}',
    chatgptUrl: config.chatgptUrl,
    connectivityIssue: () {
      final t = tunnel.health();
      return t != null && t['running'] != true ? 'the tunnel is down' : null;
    },
  );
  final batches = BatchStore(
    executions,
    reviewOf: completions.read,
    factsOf: completions.read,
  );
  review
    ..completions = completions
    ..batches = batches;
  // The user's pause / stop / resume control: checked by the execution
  // manager before any task is accepted or spawned.
  final automation = AutomationControl(
    executions,
    batches: batches,
    completions: completions,
  );
  executions.launchGate = automation.blocker;
  // Persistent autonomous development: off unless the user enables it
  // locally (./bridge autonomy enable); gates run_claude_task successors.
  // User decisions reviews required: their own lifecycle, resolved by the
  // owner's authorization and verified completion, never by the review flag.
  final decisions = UserDecisions(
    executions,
    recordOf: completions.read,
    configPath: configPath,
  );
  final autonomy = AutonomyControl(
    executions,
    recordOf: completions.read,
    decisions: decisions,
  );
  automation.autonomy = autonomy;
  tools.autonomy = autonomy;
  final reviewTools = ReviewTools(
    review,
    automation: automation,
    autonomy: autonomy,
  );
  // Completion events: created as executions finish (after evidence is
  // finalized), published to GitHub when enabled, fetched by ChatGPT.
  final github = await _githubClient(config);
  final events = CompletionEventQueue(
    config.stateDir,
    lookup: executions.get,
    github: github,
    suppressExternal: claudeSupervises,
    payloadOf: (e, id) =>
        review.completionPayload(e, id, automation.stateOf(e.projectId)),
  );
  // Claude supervisor: completion events of a project whose supervisor is
  // `claude` go to its local channel (loopback only). A missing session
  // never blocks or fails a run; the outbox retries until it is there.
  final channelOutbox = SupervisorChannelOutbox(
    config.stateDir,
    readConfig: readRawConfig,
    reviewStatusOf: (e) =>
        (completions.read(e)?['review'] as Map?)?['status'] as String?,
    mirror: events.recordSupervisorDelivery,
  );
  unawaited(channelOutbox.start());
  // Both completion channels, once the evidence is final: the GitHub event
  // (kept until MCP Events are verified end to end) and MCP Events. A
  // project supervised by Claude gets neither (both are gated off for it)
  // and the channel instead.
  completions.onCompleted = (e) {
    unawaited(events.enqueue(e));
    unawaited(mcpOutbox.enqueue(e));
    unawaited(channelOutbox.enqueue(e));
  };
  reviewTools.events = events;
  // A recorded review is not a launched successor: the subscription's task
  // is woken once more to continue (or to report why it cannot), so a
  // reviewer that stops after reviewing never strands the next cycle.
  void continueAfterReview(Execution e) {
    final succeeded = executions
        .recent(e.projectId, limit: 50)
        .any((x) => x.followsExecutionId == e.id);
    if (succeeded ||
        automation.stateOf(e.projectId) != 'enabled' ||
        automation.continuation.evaluate(e.projectId)?.authority == 'manual' ||
        autonomy.postReviewBlock(e.projectId, e) != null) {
      return;
    }
    unawaited(mcpOutbox.enqueueContinuation(e));
  }

  reviewTools.onReviewed = continueAfterReview;
  // A subscription that starts after a completion would never hear of it
  // (events are not replayed): offer the project's latest unreviewed
  // completion to it once, under its original event id.
  Future<void> offerMissedCompletion(String projectId) async {
    try {
      final id = await reconcileMissedCompletion(
        projectId,
        executions: executions,
        completions: completions,
        outbox: mcpOutbox,
      );
      if (id != null) log('MCP events: $id offered to a new subscription.');
      final latest = executions.recent(projectId, limit: 1).firstOrNull;
      if (latest != null &&
          automation.continuation.evaluate(projectId)?.reviewed == true &&
          executions.activeFor(projectId) == null) {
        continueAfterReview(latest);
      }
    } catch (e) {
      log('MCP events: reconciliation for $projectId failed: $e');
    }
  }

  mcpSubscriptions.onActivated = (p) => unawaited(offerMissedCompletion(p));

  // The continuation pass: records why nothing runs and launches a
  // published, authorized plan the reviewer's run left unlaunched (through
  // run_claude_task itself, so every gate applies).
  final reconciler = ContinuationReconciler(
    executions,
    automation: automation,
    recordOf: completions.read,
    delivery: (e) => mcpOutbox.read(continuationEventIdFor(e.id)),
    launch: (projectId, args) async {
      final out = await tools.call('run_agent_task', args);
      return '${out.structured['execution_id']}';
    },
  );
  // Authority can be granted after the review, including while the server is
  // running. Reuse the stable continuation event; never resend a delivered one.
  reconciler.changes.listen((projectId) {
    final state = reconciler.assess(projectId);
    if (state['state'] != 'awaiting_next_action') return;
    final latest = executions.recent(projectId, limit: 1).firstOrNull;
    if (latest != null) continueAfterReview(latest);
  });
  final summaries = ProjectSummaries(
    executions,
    automation: automation,
    recordOf: completions.read,
    reconciler: reconciler,
  );
  reviewTools
    ..reconciler = reconciler
    ..summaries = summaries;
  monitor
    ..summaries = summaries
    ..reconciler = reconciler
    ..events = events
    ..mcpOutbox = mcpOutbox
    ..mcpSubscriptions = mcpSubscriptions
    ..subscriptionRegistry = subscriptionRegistry
    ..automation = automation
    ..completions = completions
    ..reviewDigest = review.dashboardDigest
    ..decisionBlocker = decisions.blocker
    ..handoffPolls = () => reviewTools.handoff?.polls ?? const {};
  // The Owner Approval Center: one view of the decision store, shared by
  // the dashboard and ChatGPT's owner-decision tools.
  final approvalCenterUrl = config.relay.enabled && config.relay.remoteMonitor
      ? 'https://${config.relay.hostname}/monitor#approvals'
      : 'http://127.0.0.1:${config.port}/monitor#approvals';
  final approvals = OwnerDecisionCenter(
    decisions,
    approvalCenterUrl: approvalCenterUrl,
    authorizationsLocalOnly: config.resumeRequiresLocal,
  );
  monitor.approvals = approvals;
  // Stopping points (decision/approval required, blocker, failure, pause/stop, ended): derived from persisted state
  // and published as supported MCP events. Triggered by committed-change signals; also on start and on a new
  // subscription (so a subscriber receives the point that is current for it). Never by polling or screen text.
  final stoppingPoints = StoppingPoints(
    automation: automation,
    outbox: mcpOutbox,
    center: approvals,
    // A run that becomes held, or finishes on the wrong branch, also reaches the owner on the Mac (2026-11-24).
    desktop: config.notifyMacos
        ? (title, message) => macNotification(
            title,
            message,
            NotificationClick('held', 'http://127.0.0.1:${server.port}/monitor'),
          )
        : null,
    // A held queued request also reaches a Claude supervisor at once, as a "request held" channel event (2026-11-25).
    channel: (event) => channelOutbox.enqueueEvent('${event['event_id']}', '${event['project']}', event),
  )..listen();
  monitor.stoppingPoints = stoppingPoints;
  // Durable one-time transitions (owner.decision_recorded, work.started): derived from the permanent decision,
  // proposal and execution records, published once after the state is committed, never replayed from before the
  // first scan and never to a subscription created later.
  final transitions = TransitionEvents(
    automation: automation,
    outbox: mcpOutbox,
    center: approvals,
  )..listen();
  monitor.transitionEvents = transitions;
  final activated = mcpSubscriptions.onActivated;
  mcpSubscriptions.onActivated = (p) {
    activated?.call(p);
    unawaited(stoppingPoints.reconcile(p));
  };
  // An owner action is acted on when it is recorded, from any path (Monitor, ChatGPT tool or CLI): continuation
  // eligibility is recomputed and an already-authorized exact successor is launched once if every gate permits.
  // Nothing waits for a future execution.completed event; the reconciler is serialized per project and idempotent.
  decisions.changes.listen((projectId) {
    unawaited(reconciler.reconcile(projectId, trigger: 'owner_decision'));
  });
  reviewTools.approvalCenterUrl = approvalCenterUrl;
  tools
    ..review = reviewTools
    ..batches = batches
    ..control = (ControlTools(
      automation,
      resumeRequiresLocal: config.resumeRequiresLocal,
      approvalCenterUrl: approvalCenterUrl,
    )..center = approvals);
  // What this build serves now, with all tool suites attached, for comparison
  // with what ChatGPT last fetched.
  try {
    writePrivateFile(
      servedToolSignaturePath('${config.stateDir}/mcp_activity.json'),
      jsonEncode({
        'signature': toolListSignature(tools.definitions()),
        'at': DateTime.now().toUtc().toIso8601String(),
      }),
    );
  } catch (_) {}
  server.monitor = MonitorRoutes(
    service: monitor,
    peer: LocalPeer(connections: server.connections),
    webRoot: _webRoot(),
    htmlRoot: _htmlRoot(),
    port: () => server.port,
    allowStop: config.monitorAllowStop,
    allowLaunch: config.monitorAllowLaunch,
    launch: (projectId, args) async {
      final out = await tools.runOwnerTask({...args, 'project': projectId});
      return out.structured;
    },
    diagnostics: ConnectionDiagnostics(
      port: () => server.port,
      selfProbeSecret: server.selfProbeSecret,
      authStats: server.authStats,
      tunnel: tunnel,
      oauth: oauth,
    ),
  );
  // Signed-in, read-only dashboard through the VPS relay (opt-in).
  if (config.relay.enabled && config.relay.remoteMonitor && oauth != null) {
    server.monitor!.remote = RemoteMonitorAccess(
      hostname: config.relay.hostname,
      sessionsPath: '${config.stateDir}/monitor_remote_sessions.json',
      passphrasePath: passphrase.path,
      checkOwner: (p) =>
          oauth.verifyOwner(p, surface: 'Remote dashboard sign-in'),
    );
  }
  try {
    await server.start();
  } on SocketException catch (e) {
    log(
      'Cannot listen on ${config.host}:${config.port}: ${e.message}. '
      'Is the bridge already running?',
    );
    blocked(
      'Port ${config.port} is in use by another program (${e.message}); '
      'free it or change "port", then ./bridge up.',
      69,
    );
  }
  File('${config.stateDir}/bridge.pid').writeAsStringSync('$pid');
  log(
    'Bridge listening on http://${config.host}:${server.port}/mcp '
    '(auth: ${config.authMode.name}; projects: '
    '${config.projects.map((p) => p.id).join(', ')}). '
    'Dashboard: ./bridge monitor',
  );

  // Executions that finished while the bridge was down get their completion
  // record (and notification) now; later ones as they finish.
  unawaited(
    completions
        .start()
        .catchError((Object e) {
          log('Completion monitoring failed to start: $e');
        })
        // After reclassification, so the pass judges current evidence.
        .whenComplete(() {
          _recontinueReclassified(
            config,
            executions,
            completions,
            mcpOutbox,
            automation,
          );
          reconciler.start();
        }),
  );
  unawaited(events.start());
  mcpOutbox.start(); // Resumes deliveries pending before a restart.
  // A retired project is never scanned: its data stays on disk, nothing runs for it.
  for (final p in config.activeProjects) {
    unawaited(offerMissedCompletion(p.id));
    unawaited(stoppingPoints.reconcile(p.id));
    unawaited(transitions.reconcile(p.id));
  }
  // A review recorded without a continuation event (before this bridge
  // sent them, or while it was down) is continued once: only each
  // project's latest execution, still reviewed and without a successor.
  for (final p in config.activeProjects) {
    if (executions.activeFor(p.id) != null) continue;
    final latest = executions
        .recent(p.id, limit: 1)
        .where((x) => !isActive(x.state))
        .firstOrNull;
    if (latest == null ||
        mcpOutbox.read(continuationEventIdFor(latest.id)) != null ||
        !{
          'reviewed',
          'needs_correction',
        }.contains(completions.reviewOf(latest)['status'])) {
      continue;
    }
    log('Continuation of ${latest.id} was never sent; sending it once.');
    continueAfterReview(latest);
  }

  await tunnel.startOrAdopt();
  // The VPS relay: its remote-only listener first, then the SSH tunnel.
  if (config.relay.enabled) {
    try {
      await server.startRelay(config.relay.localPort, config.relay.hostname);
      await relay.startOrAdopt();
    } on SocketException catch (e) {
      log(
        'Relay listener 127.0.0.1:${config.relay.localPort} unavailable '
        '(${e.message}); the SSH relay was not started.',
      );
    }
  } else {
    await relay.startOrAdopt(); // Records a configuration problem, if any.
  }
  final rotation = Timer.periodic(
    const Duration(hours: 1),
    (_) => rotateAllLogs(config.stateDir),
  );
  if (config.tunnelCommand == null && config.publicUrl != null) {
    log('ChatGPT MCP server URL: ${config.publicUrl}/mcp');
  }

  final done = Completer<void>();
  // Set at entry: a second SIGTERM (launchd and ./bridge down may both
  // send one) must not run a second, overlapping shutdown.
  var shuttingDown = false;
  Future<void> shutdown(ProcessSignal s) async {
    if (shuttingDown) return;
    shuttingDown = true;
    log(
      'Received $s; shutting down. Running Claude Code tasks keep running '
      'and are re-adopted on the next start.',
    );
    relay.shutdown();
    tunnel.shutdown();
    reconciler.dispose();
    monitor.dispose();
    completions.dispose();
    automation.dispose();
    events.dispose();
    mcpOutbox.dispose();
    activity.dispose();
    executions.dispose();
    await server.close();
    final pidFile = File('${config.stateDir}/bridge.pid');
    if (pidFile.existsSync()) pidFile.deleteSync();
    rotation.cancel();
    guard?.stopped('$s (./bridge down, stop or restart)');
    await logSink?.flush();
    done.complete();
  }

  ProcessSignal.sigint.watch().listen(shutdown);
  ProcessSignal.sigterm.watch().listen(shutdown);
  await done.future;
  exit(0);
}

void _setPassphrase(OwnerPassphrase passphrase) {
  if (!stdin.hasTerminal) {
    stderr.writeln('Run set-passphrase in an interactive terminal.');
    exit(64);
  }
  stdin.echoMode = false;
  try {
    stdout.write('New owner passphrase (min 12 characters): ');
    final a = stdin.readLineSync() ?? '';
    stdout.write('\nRepeat: ');
    final b = stdin.readLineSync() ?? '';
    stdout.writeln();
    if (a != b) {
      stderr.writeln('Passphrases do not match.');
      exit(65);
    }
    if (a.length < 12) {
      stderr.writeln('Use at least 12 characters.');
      exit(65);
    }
    passphrase.set(a);
    stdout.writeln(
      'Passphrase saved (PBKDF2 hash only) to ${passphrase.path}.',
    );
  } finally {
    stdin.echoMode = true;
  }
}

String _defaultConfigPath() {
  final script = File.fromUri(Platform.script);
  final root = script.parent.parent.path;
  return '$root/config/bridge.json';
}

class _Args {
  _Args(List<String> argv) {
    for (var i = 0; i < argv.length; i++) {
      final a = argv[i];
      if (a.startsWith('--')) {
        final eq = a.indexOf('=');
        if (eq > 0) {
          _options[a.substring(2, eq)] = a.substring(eq + 1);
        } else if (i + 1 < argv.length && !argv[i + 1].startsWith('--')) {
          _options[a.substring(2)] = argv[++i];
        } else {
          _options[a.substring(2)] = 'true';
        }
      } else {
        command ??= a;
        positional.add(a);
      }
    }
  }

  String? command;
  final List<String> positional = [];
  final Map<String, String> _options = {};
  String? option(String name) => _options[name];
  bool flag(String name) => _options[name] == 'true';
}

int? _runningPid(BridgeConfig config) {
  final f = File('${config.stateDir}/bridge.pid');
  if (!f.existsSync()) return null;
  final pid = int.tryParse(f.readAsStringSync().trim());
  if (pid == null) return null;
  final r = Process.runSync('ps', ['-o', 'command=', '-p', '$pid']);
  final cmd = (r.stdout as String);
  return r.exitCode == 0 && cmd.contains('bridge') ? pid : null;
}

String _root() => File.fromUri(Platform.script).parent.parent.path;

String _configPath(_Args args) =>
    File(args.option('config') ?? _defaultConfigPath()).absolute.path;

Launchd _launchd(BridgeConfig config, _Args args) => Launchd(
  stateDir: config.stateDir,
  settings: ServiceSettings.fromJson(config.services),
  root: _root(),
  configPath: _configPath(args),
);

Future<bool> _healthy(BridgeConfig config) async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
  try {
    final req = await client.getUrl(
      Uri.parse('http://127.0.0.1:${config.port}/healthz'),
    );
    final res = await req.close();
    await res.drain<void>();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  } finally {
    client.close(force: true);
  }
}

/// Waits for the server's health endpoint and (with a tunnel) its URL.
Future<bool> _awaitServer(BridgeConfig config, {int seconds = 60}) async {
  for (var i = 0; i < seconds * 2; i++) {
    if (await _healthy(config)) {
      if (config.tunnel.mode != TunnelMode.quick) return true;
      for (var j = 0; j < 40; j++) {
        if (File('${config.stateDir}/public_url').existsSync()) break;
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      return true;
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return false;
}

/// The agent's own report after it starts: running, standby or blocked.
/// The agent's settled state, written after [since] (taken before the
/// agent was (re)started, so a fast start is not missed).
Future<Map<String, Object?>> _awaitAgent(
  BridgeConfig config, {
  DateTime? since,
}) async {
  final path = ServiceGuard.statePath(config.stateDir, agentService);
  since ??= DateTime.now().toUtc();
  for (var i = 0; i < 60; i++) {
    final f = File(path);
    if (f.existsSync()) {
      try {
        final s = (jsonDecode(f.readAsStringSync()) as Map)
            .cast<String, Object?>();
        final at = DateTime.tryParse('${s['changed_at']}');
        final settled =
            s['state'] == 'standby' ||
            s['state'] == 'blocked' ||
            s['state'] == 'crash_loop' ||
            (s['state'] == 'running' && s['checks'] != null);
        if (settled && at != null && !at.isBefore(since)) return s;
      } catch (_) {}
    }
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }
  return {'state': 'starting'};
}

void _tail(String path, int n) {
  final f = File(path);
  if (!f.existsSync()) return;
  final lines = f.readAsLinesSync();
  stdout.writeln('--- ${f.path} (last $n lines)');
  for (final l in lines.skip(lines.length > n ? lines.length - n : 0)) {
    stdout.writeln(l);
  }
}

/// `./bridge up`: server first (moving a terminal-started one into the
/// background service, tunnel kept), then the handoff agent. Starts no
/// Claude Code task and changes no handoff, autonomy or automation switch.
Future<int> _up(BridgeConfig config, _Args args) async {
  final l = _launchd(config, args);
  final state = config.stateDir;
  if (config.authMode == AuthMode.oauth &&
      !File('$state/owner_passphrase.json').existsSync()) {
    stderr.writeln(
      'No owner passphrase is set. Run ./bridge set-passphrase first.',
    );
    return 78;
  }
  for (final b in [
    'bridge_server',
    'chatgpt_handoff',
    'bridge_launcher',
    'bridge_launcher_server',
  ]) {
    if (!File('${_root()}/build/$b').existsSync()) {
      stderr.writeln('build/$b is missing; run ./bridge up (it builds first).');
      return 70;
    }
  }
  for (final s in serviceNames) {
    ServiceGuard.reset(state, s);
  }
  serviceLog(state, 'launcher', './bridge up');
  final job = l.state(serverService);
  final legacy = _runningPid(config);
  if (legacy != null && !ownedByJob(job, legacy)) {
    stdout.writeln(
      'Moving the bridge server started from a terminal (pid $legacy) to the '
      'background service; the tunnel and its URL are kept.',
    );
    await _stop(config, stopTasks: false, keepTunnel: true);
  }
  stdout.writeln('Bridge server: ${l.up(serverService)}');
  if (!await _awaitServer(config)) {
    stderr.writeln(
      'The bridge server did not become healthy; the handoff agent was not '
      'started. Last log lines:',
    );
    _tail('${logsDir(state)}/$serverService.log', 15);
    _tail('$state/bridge.log', 15);
    return 1;
  }
  if (config.chatgptHandoff == null) {
    stdout.writeln(
      'Handoff agent: not configured (no chatgpt_handoff); skipped.',
    );
  } else {
    final since = DateTime.now().toUtc();
    final result = l.up(agentService);
    stdout.writeln('Handoff agent: $result');
    final a = result == 'already running'
        ? ServiceGuard(config.stateDir, agentService).read()
        : await _awaitAgent(config, since: since);
    stdout.writeln(
      '  ${a['state']}${a['reason'] == null ? '' : ': ${a['reason']}'}',
    );
  }
  stdout.writeln();
  final st = await SystemStatus.collect(config, launchd: l);
  stdout.write(st.render());
  return st.exitCode == 1 ? 1 : 0;
}

/// `./bridge down`: both services stop and stay stopped (also across
/// logins). Claude Code tasks keep running and are re-adopted by the next
/// start; no state is deleted.
Future<int> _down(BridgeConfig config, _Args args) async {
  final l = _launchd(config, args);
  final state = config.stateDir;
  serviceLog(state, 'launcher', './bridge down');
  stdout.writeln('Handoff agent: ${l.down(agentService)}');
  // An agent started in a terminal is stopped too (it finishes the handoff
  // it is sending; a message being sent is never resent).
  final owner = AgentLock(state).owner();
  if (owner != null) {
    Process.killPid(owner, ProcessSignal.sigterm);
    for (var i = 0; i < 600 && processAlive(owner); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    stdout.writeln(
      'Handoff agent started from a terminal (pid $owner): stopped',
    );
  }
  final keep = args.flag('keep-tunnel');
  if (keep) File('$state/keep_tunnel').writeAsStringSync('1');
  final server = l.down(serverService);
  stdout.writeln('Bridge server: $server');
  // launchd's SIGTERM is enough; only a server outside launchd (or one
  // still running after 10 s) gets a SIGTERM of its own.
  for (
    var i = 0;
    server == 'stopped' && i < 100 && _runningPid(config) != null;
    i++
  ) {
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }
  if (_runningPid(config) != null) {
    await _stop(config, stopTasks: false, keepTunnel: keep);
  }
  final active = ExecutionManager(config)..loadRecords();
  final running = active
      .recent(null, limit: 50)
      .where((e) => isActive(e.state))
      .map((e) => e.id)
      .toList();
  active.dispose();
  stdout.writeln(
    'Both services are stopped and stay stopped until ./bridge up. '
    '${running.isEmpty ? 'No Claude Code task is running.' : 'Claude Code keeps running ${running.join(', ')}; the next ./bridge up re-adopts it.'}',
  );
  return 0;
}

/// `./bridge restart` for the background services: the tunnel is kept.
/// (./bridge restarts a terminal-started server itself.)
Future<int> _restart(BridgeConfig config, _Args args) async {
  final l = _launchd(config, args);
  final state = config.stateDir;
  serviceLog(state, 'launcher', './bridge restart');
  if (!l.state(serverService).loaded) {
    stderr.writeln('The background services are not running; use ./bridge up.');
    return 1;
  }
  // --agent: only the handoff agent (the server, MCP and Claude tasks are
  // not touched).
  if (!args.flag('agent')) {
    File('$state/keep_tunnel').writeAsStringSync('1');
    File('$state/keep_relay').writeAsStringSync('1');
    stdout.writeln(
      'Bridge server: ${await l.restart(serverService, progress: stdout.writeln)}',
    );
    if (!await _awaitServer(config)) {
      stderr.writeln('The bridge server did not become healthy:');
      _tail('${logsDir(state)}/$serverService.log', 15);
      return 1;
    }
  }
  // --server: only the server (a handoff being sent is never interrupted).
  if (config.chatgptHandoff != null && !args.flag('server')) {
    final since = DateTime.now().toUtc();
    stdout.writeln(
      'Handoff agent: ${l.state(agentService).loaded ? await l.restart(agentService, progress: stdout.writeln) : l.up(agentService)}',
    );
    final a = await _awaitAgent(config, since: since);
    stdout.writeln(
      '  ${a['state']}${a['reason'] == null ? '' : ': ${a['reason']}'}',
    );
  }
  stdout.writeln();
  final st = await SystemStatus.collect(config, launchd: l);
  stdout.write(st.render());
  return st.exitCode == 1 ? 1 : 0;
}

Future<int> _doctor(BridgeConfig config, _Args args) async {
  final l = _launchd(config, args);
  final manager = ExecutionManager(config);
  final checks = await doctor(
    config,
    launchd: l,
    root: _root(),
    configPath: _configPath(args),
    subscription: (p) async {
      final v = await manager.preflight(p);
      return '${v.ok ? 'OK' : 'REFUSED'} — ${v.reason}';
    },
  );
  manager.dispose();
  var failed = 0;
  for (final c in checks) {
    final tag = c.ok
        ? (c.warning ? 'WARN' : 'PASS')
        : (c.warning ? 'WARN' : 'FAIL');
    if (tag == 'FAIL') failed++;
    stdout.writeln('$tag  ${c.name}: ${c.detail}');
    if (!c.ok && c.fix != null) stdout.writeln('      Fix: ${c.fix}');
  }
  stdout.writeln();
  final st = await SystemStatus.collect(config, launchd: l);
  stdout.write(st.render());
  return failed == 0 && st.exitCode != 2 ? 0 : 1;
}

Future<int> _logs(BridgeConfig config, _Args args) async {
  final state = config.stateDir;
  final files = {
    'services': '${logsDir(state)}/services.log',
    'server': '${logsDir(state)}/$serverService.log',
    'bridge': '$state/bridge.log',
    'agent': '${logsDir(state)}/$agentService.log',
    'tunnel': '$state/tunnel.log',
    'relay': '$state/relay.log',
  };
  final which = args.positional.length > 1 ? args.positional[1] : null;
  final n =
      int.tryParse(args.option('lines') ?? '') ??
      int.tryParse(which ?? '') ??
      40;
  final chosen = [
    for (final e in files.entries)
      if (which == null || int.tryParse(which) != null || e.key == which)
        if (File(e.value).existsSync()) e.value,
  ];
  if (chosen.isEmpty) {
    stderr.writeln('No logs yet${which == null ? '' : ' for $which'}.');
    return 1;
  }
  if (args.flag('follow')) {
    final p = await Process.start('tail', [
      '-n',
      '$n',
      '-F',
      ...chosen,
    ], mode: ProcessStartMode.inheritStdio);
    return p.exitCode;
  }
  for (final f in chosen) {
    _tail(f, n);
  }
  return 0;
}

Future<int> _stop(
  BridgeConfig config, {
  required bool stopTasks,
  bool keepTunnel = false,
}) async {
  final pid = _runningPid(config);
  if (keepTunnel && pid != null) {
    File('${config.stateDir}/keep_tunnel').writeAsStringSync('1');
    File('${config.stateDir}/keep_relay').writeAsStringSync('1');
  }
  if (pid == null) {
    stdout.writeln('Bridge is not running.');
  } else {
    Process.killPid(pid, ProcessSignal.sigterm);
    var exited = false;
    for (var i = 0; i < 50 && !exited; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      exited = _runningPid(config) == null;
    }
    if (!exited) Process.killPid(pid, ProcessSignal.sigkill);
    stdout.writeln(
      exited ? 'Bridge stopped.' : 'Bridge did not exit in 5 s; killed.',
    );
  }
  // Tasks are stopped after the server exits so only one process owns them.
  if (stopTasks) {
    final manager = ExecutionManager(config);
    await manager.init();
    await manager.stopAll();
    manager.dispose();
    stdout.writeln('Active Claude Code tasks stopped.');
  }
  return 0;
}

/// Calls a bridge tool on the locally running server, authenticating with a
/// freshly minted five-minute token.
/// Read-only: every published event of a project in a time range, its webhook attempts and outcomes, and what can be
/// tied to its exact id (EventDeliveryAudit). Reads durable state and logs directly; needs no running server.
int _auditMcpEvents(BridgeConfig config, _Args args) {
  final project = args.option('project');
  DateTime? at(String name) {
    final v = args.option(name);
    return v == null ? null : DateTime.tryParse(v)?.toUtc() ?? (throw FormatException('--$name is not an ISO-8601 time: $v'));
  }
  if (args.positional.length != 2 || project == null || config.project(project) == null) {
    stderr.writeln('events audit --project id [--from 2026-11-17T00:00:00Z] [--to 2026-11-18T00:00:00Z] [--json]');
    return 64;
  }
  final DateTime? from, to;
  try {
    from = at('from');
    to = at('to');
  } on FormatException catch (e) {
    stderr.writeln(e.message);
    return 64;
  }
  final audit = EventDeliveryAudit(config.stateDir).run(project, from: from, to: to);
  stdout.writeln(args.flag('json') ? const JsonEncoder.withIndent('  ').convert(audit) : EventDeliveryAudit.render(audit));
  return 0;
}

Future<int> _retryMcpEvent(BridgeConfig config, _Args args) async {
  final project = args.option('project');
  final event = args.option('event');
  final subscription = args.option('subscription');
  if (args.positional.length != 2 ||
      args.positional[1] != 'retry' ||
      project == null ||
      config.project(project) == null ||
      event == null ||
      subscription == null) {
    stderr.writeln(
      'events retry --project id --event evt-… --subscription sub_…\n'
      'events audit --project id [--from ISO] [--to ISO] [--json]   (read-only delivery audit)',
    );
    return 64;
  }
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 10);
  try {
    final uri = Uri(
      scheme: 'http',
      host: '127.0.0.1',
      port: config.port,
      pathSegments: [
        'monitor',
        'api',
        'projects',
        project,
        'events',
        event,
        'retry',
      ],
    );
    final req = await client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    req.headers.set('X-Bridge-Monitor-Action', 'retry_event');
    req.write(
      jsonEncode({'confirm': project, 'subscription_id': subscription}),
    );
    final res = await req.close().timeout(const Duration(seconds: 10));
    stdout.writeln(
      await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 10)),
    );
    return res.statusCode == 200 ? 0 : 1;
  } on Object catch (e) {
    stderr.writeln(
      'Retry request could not be confirmed: $e. Inspect delivery state before trying again.',
    );
    return 1;
  } finally {
    client.close(force: true);
  }
}

Future<int> _callLocal(
  BridgeConfig config,
  OAuthServer Function() oauth,
  String tool,
  Map<String, Object?> arguments,
) async {
  if (_runningPid(config) == null) {
    stderr.writeln('The bridge is not running. Start it with ./bridge start');
    return 1;
  }
  final client = HttpClient();
  try {
    final req = await client.postUrl(
      Uri.parse('http://127.0.0.1:${config.port}/mcp'),
    );
    req.headers.contentType = ContentType.json;
    if (config.authMode == AuthMode.oauth) {
      final token = oauth().issueLocalToken(const Duration(minutes: 5));
      req.headers.set('Authorization', 'Bearer $token');
    }
    req.write(
      jsonEncode({
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'tools/call',
        'params': {'name': tool, 'arguments': arguments},
      }),
    );
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    if (res.statusCode != 200) {
      stderr.writeln('Bridge returned HTTP ${res.statusCode}: $body');
      return 1;
    }
    final result = (jsonDecode(body) as Map)['result'] as Map;
    final text = ((result['content'] as List).first as Map)['text'];
    (result['isError'] == true ? stderr : stdout).writeln(text);
    return result['isError'] == true ? 1 : 0;
  } finally {
    client.close(force: true);
  }
}

/// Opens the dashboard with a single-use login code (valid two minutes).
/// Pause / stop / resume. Goes through the running bridge (so a running
/// task is cancelled by the process that supervises it); falls back to
/// writing the persisted state when the bridge is not running.
Future<int> _automation(
  BridgeConfig config,
  OAuthServer Function() oauth,
  _Args args,
) async {
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final project =
      args.option('project') ??
      (config.projects.length == 1 ? config.projects.single.id : null);
  if (project == null || config.project(project) == null) {
    stderr.writeln('Use --project <id>.');
    return 64;
  }
  if (sub == 'recover') {
    // The owner's recovery authorization after a cancellation, recorded on
    // the Mac (the same locked record authorize_cancelled_execution_recovery
    // writes; safe while the bridge runs, like ./bridge decisions decide).
    final exec = args.option('execution');
    final request = args.option('request');
    if (exec == null || request == null || request.trim().length < 10) {
      stderr.writeln(
        'automation recover needs --execution <cancelled id> and --request '
        '"<the owner\'s own words authorizing recovery>".',
      );
      return 64;
    }
    final manager = ExecutionManager(config)..loadRecords();
    try {
      final r = CancellationRecovery(manager).authorize(
        project,
        exec,
        userRequest: request,
        by: 'local CLI on the Mac (./bridge automation recover)',
      );
      stdout.writeln(const JsonEncoder.withIndent('  ').convert(r));
      return 0;
    } on StateError catch (e) {
      stderr.writeln('${e.message} Nothing was recorded.');
      return 1;
    } on ArgumentError catch (e) {
      stderr.writeln('${e.message} Nothing was recorded.');
      return 64;
    } finally {
      manager.dispose();
    }
  }
  if (_runningPid(config) != null) {
    final tool = switch (sub) {
      'pause' => 'pause_automation',
      'stop' => 'stop_automation',
      'resume' => 'resume_automation',
      _ => 'get_automation_status',
    };
    return _callLocal(config, oauth, tool, {
      'project': project,
      if (sub == 'resume')
        'user_request': 'Resumed by the user with ./bridge automation resume.',
      if (sub == 'pause' || sub == 'stop') 'reason': 'local CLI',
    });
  }
  final manager = ExecutionManager(config);
  final control = AutomationControl(manager);
  final Object result = switch (sub) {
    'pause' => control.pause(project, by: 'local CLI (bridge not running)'),
    'stop' => await control.stop(project, by: 'local CLI (bridge not running)'),
    'resume' => await control.resume(
      project,
      by: 'local CLI (bridge not running)',
      userRequest: 'Resumed by the user with ./bridge automation resume.',
    ),
    _ => control.status(project),
  };
  stdout.writeln(const JsonEncoder.withIndent('  ').convert(result));
  control.dispose();
  manager.dispose();
  return 0;
}

/// The GitHub completion publisher, when enabled and safe: a dedicated
/// repository that is not any project's own remote.
Future<GithubClient?> _githubClient(BridgeConfig config) async {
  final GithubSettings? settings;
  try {
    settings = GithubSettings.fromJson(config.githubEvents);
  } on ArgumentError catch (e) {
    log('GitHub completion events disabled: ${e.message}');
    return null;
  }
  if (settings == null) return null;
  final conflict = await repoConflict(config, settings.repo);
  if (conflict != null) {
    log('GitHub completion events disabled: $conflict');
    return null;
  }
  log('GitHub completion events enabled: ${settings.repo} (${settings.mode}).');
  return GithubClient(settings);
}

Future<int> _github(BridgeConfig config, _Args args) async {
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final encoder = const JsonEncoder.withIndent('  ');
  final client = await _githubClient(config);
  // Never ExecutionManager.init() here: that would adopt the running
  // bridge's tasks. Executions are read from their persisted records.
  final manager = ExecutionManager(config);
  Execution? lookup(String id) {
    final f = File('${config.stateDir}/executions/$id/meta.json');
    if (!RegExp(r'^exec_\d{8}_\d{6}_[0-9a-f]{6}$').hasMatch(id) ||
        !f.existsSync()) {
      return null;
    }
    return Execution.fromJson(
      jsonDecode(f.readAsStringSync()) as Map<String, dynamic>,
      f.parent.path,
    );
  }

  final monitor = MonitorService(manager);
  final review = ReviewService(monitor)
    ..completions = CompletionStore(manager, facts: (_) async => const {});
  final automation = AutomationControl(manager);
  final queue = CompletionEventQueue(
    config.stateDir,
    lookup: lookup,
    github: client,
    payloadOf: (e, id) =>
        review.completionPayload(e, id, automation.stateOf(e.projectId)),
  );
  try {
    switch (sub) {
      case 'check':
        if (client == null) {
          stdout.writeln(
            'GitHub completion events are disabled (see github_events in '
            'the config, and ./bridge logs for why).',
          );
          return 1;
        }
        final r = await client.check();
        stdout.writeln(encoder.convert(r));
        return r['ok'] == true ? 0 : 1;
      case 'status':
        for (final ev in queue.all().reversed.take(20)) {
          stdout.writeln(
            '${ev['event_id']}  ${ev['state']}  ${ev['channel']}'
            '${(ev['published'] as Map?)?['url'] == null ? '' : '  ${(ev['published'] as Map)['url']}'}'
            '${ev['acknowledged_at'] == null ? '' : '  fetched by ChatGPT ${ev['acknowledged_at']}'}'
            '${ev['last_error'] == null ? '' : '  error: ${ev['last_error']}'}',
          );
        }
        return 0;
      case 'retry':
        final id = args.positional.length > 2 ? args.positional[2] : null;
        if (id == null) {
          stderr.writeln('github retry <event_id>');
          return 64;
        }
        stdout.writeln(encoder.convert(await queue.retry(id)));
        return 0;
      case 'test-event':
        if (client == null) {
          stderr.writeln('Enable github_events first (./bridge github check).');
          return 1;
        }
        final project = args.option('project') ?? config.projects.first.id;
        final latest =
            Directory('${config.stateDir}/executions')
                .listSync()
                .map(
                  (d) => lookup(
                    d.uri.pathSegments.where((s) => s.isNotEmpty).last,
                  ),
                )
                .whereType<Execution>()
                .where((e) => e.projectId == project && !isActive(e.state))
                .toList()
              ..sort((a, b) => b.createdAt.compareTo(a.createdAt));
        if (latest.isEmpty) {
          stderr.writeln('No finished execution of $project to describe.');
          return 1;
        }
        final ev = await queue.testEvent(latest.first);
        stdout.writeln(encoder.convert(ev));
        return ev?['state'] == 'published' ? 0 : 1;
    }
    stderr.writeln('Use: github check|status|retry <event_id>|test-event');
    return 64;
  } finally {
    queue.dispose();
    automation.dispose();
    monitor.dispose();
    manager.dispose();
  }
}

/// Persistent autonomous development: a file read on every launch, so a
/// change takes effect immediately whether or not the bridge is running.
int _autonomy(BridgeConfig config, _Args args) {
  final manager = ExecutionManager(config)..loadRecords();
  final store = CompletionStore(manager, facts: (_) async => const {});
  final autonomy = AutonomyControl(
    manager,
    recordOf: store.read,
    decisions: UserDecisions(
      manager,
      recordOf: store.read,
      configPath: _configPath(args),
    ),
  );
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final project =
      args.option('project') ??
      (sub == 'status' || config.projects.length != 1
          ? null
          : config.projects.single.id);
  final encoder = const JsonEncoder.withIndent('  ');
  try {
    switch (sub) {
      case 'enable':
      case 'disable':
        if (project == null || config.project(project) == null) {
          stderr.writeln('$sub needs --project <id>.');
          return 64;
        }
        if (sub == 'disable') {
          autonomy.disable(project, by: 'local CLI');
          stdout.writeln(
            'Autonomous development for $project is OFF. Nothing new starts '
            'automatically; a running task is not cancelled (use '
            './bridge automation stop for that).',
          );
          return 0;
        }
        final removed = [
          for (final o in const [
            'cooldown-minutes',
            'max-cycles-per-day',
            'max-usd-per-day',
          ])
            if (args.option(o) != null) '--$o',
        ];
        if (removed.isNotEmpty) {
          stderr.writeln(
            '${removed.join(', ')}: removed by the owner\'s decision '
            '(2026-10-27). Authorized development has no daily cycle cap, '
            'usage budget or cooldown.',
          );
          return 64;
        }
        final s = autonomy.enable(
          project,
          by: 'local CLI',
          maxTaskMinutes: int.tryParse(args.option('max-task-minutes') ?? ''),
          objective: args.option('objective'),
          scope: args.option('scope'),
          fromExecution: args.option('from-execution'),
        );
        stdout
          ..writeln('Autonomous development for $project is ON:')
          ..writeln(encoder.convert(s))
          ..writeln(
            'After each execution ChatGPT reviews, it may start exactly one '
            'successor (follows_execution_id) without asking you again: the '
            'next milestone after an accepted review, or a corrective cycle '
            'after needs_correction (any number, each independently reviewed; '
            'an identical assignment that made no progress is refused). '
            'Protected operations are never authorized. Turn it off '
            'with ./bridge autonomy disable --project $project.',
          );
        return 0;
      case 'status':
        for (final p in config.projects) {
          if (project != null && p.id != project) continue;
          stdout.writeln('${p.id}:\n${encoder.convert(autonomy.status(p.id))}');
        }
        return 0;
    }
  } on ArgumentError catch (e) {
    stderr.writeln(e.message);
    return 64;
  } finally {
    manager.dispose();
  }
  stderr.writeln('Use: autonomy status|enable|disable');
  return 64;
}

/// User decisions: status, the user's
/// own decision on a judgment question, or withdrawal.
/// Engineering milestones of one execution: show them (registered or
/// derived), or register a list from a JSON file for a run that started
/// without them. Writes only `milestones.json` in that execution's
/// directory; the running task is not touched.
/// `saved-proposal save --project P --file F` stores exact propose_next_assignment arguments (F holds them, or an object
/// whose `arguments` or `registration_call.arguments` holds them) for the reviewer to recover from the handoff;
/// `show` and `clear` read and remove it. Saving publishes, approves and launches nothing.
int _savedProposal(BridgeConfig config, _Args args) {
  final sub = args.positional.length > 1 ? args.positional[1] : 'show';
  final project = config.project(args.option('project') ?? '');
  if (project == null) {
    stderr.writeln('saved-proposal $sub needs --project <a configured project id>.');
    return 64;
  }
  final store = SavedProposals(config.stateDir);
  final encoder = const JsonEncoder.withIndent('  ');
  switch (sub) {
    case 'show':
      stdout.writeln(encoder.convert(store.read(project.id)));
      return 0;
    case 'clear':
      stdout.writeln(store.clear(project.id) ? 'Cleared the saved proposal of ${project.id}.' : 'No saved proposal for ${project.id}.');
      return 0;
    case 'save':
      final file = args.option('file');
      if (file == null) {
        stderr.writeln('saved-proposal save needs --file <arguments.json>.');
        return 64;
      }
      try {
        final raw = jsonDecode(File(file).readAsStringSync()) as Map;
        final arguments = ((raw['registration_call'] as Map?)?['arguments'] ?? raw['arguments'] ?? raw) as Map;
        final manager = ExecutionManager(config)..loadRecords();
        final predecessor = manager.get('${arguments['follows_execution_id']}');
        Map? review;
        if (predecessor != null) {
          final completion = File('${predecessor.dir}/completion.json');
          if (completion.existsSync()) review = (jsonDecode(completion.readAsStringSync()) as Map)['review'] as Map?;
        }
        final saved = store.save(
          project,
          arguments.cast<String, Object?>(),
          predecessor: predecessor,
          predecessorReview: review,
          allowed: ReviewTools.proposeArguments,
        );
        stdout.writeln('Saved for ${project.id} after ${saved['follows_execution_id']} (arguments ${saved['arguments_sha256']}). Nothing was published or approved.');
        return 0;
      } on StateError catch (e) {
        stderr.writeln('Not saved: ${e.message}');
        return 1;
      } on Object catch (e) {
        stderr.writeln('Not saved: $e');
        return 1;
      }
    default:
      stderr.writeln('saved-proposal save | show | clear --project <id>');
      return 64;
  }
}

int _milestones(BridgeConfig config, _Args args) {
  final manager = ExecutionManager(config)..loadRecords();
  final sub = args.positional.length > 1 ? args.positional[1] : 'show';
  final e = manager.get(args.option('execution') ?? '');
  if (e == null) {
    stderr.writeln('milestones $sub needs --execution <an execution id>.');
    return 64;
  }
  final encoder = const JsonEncoder.withIndent('  ');
  final statusFile = config.project(e.projectId)?.statusFile;
  try {
    switch (sub) {
      case 'show':
        final m = MilestoneStore.of(e, statusFile);
        stdout.writeln(
          encoder.convert({'source': m?.source, 'milestones': m?.list}),
        );
        return 0;
      case 'register':
        final file = args.option('file');
        if (file == null) {
          stderr.writeln('milestones register needs --file <milestones.json>.');
          return 64;
        }
        final r = MilestoneStore.register(
          e,
          normalizeMilestones(jsonDecode(File(file).readAsStringSync())),
          source: 'registered by the owner',
          by: args.option('by') ?? 'the owner on the Mac (./bridge milestones)',
          replace: args.flag('replace'),
        );
        stdout.writeln(encoder.convert(r));
        return 0;
    }
  } on ToolError catch (err) {
    stderr.writeln(err.message);
    return 65;
  }
  stderr.writeln(
    'Use: milestones show|register --execution <id> [--file f] [--replace]',
  );
  return 64;
}

int _decisions(BridgeConfig config, _Args args) {
  final manager = ExecutionManager(config)..loadRecords();
  final store = CompletionStore(manager, facts: (_) async => const {});
  final decisions = UserDecisions(
    manager,
    recordOf: store.read,
    configPath: _configPath(args),
  );
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final project =
      args.option('project') ??
      (config.projects.length == 1 ? config.projects.single.id : null);
  final encoder = const JsonEncoder.withIndent('  ');
  try {
    switch (sub) {
      case 'status':
        for (final p in config.projects) {
          if (project != null && p.id != project) continue;
          stdout.writeln(
            '${p.id}:\n${encoder.convert(decisions.forProject(p.id))}',
          );
        }
        return 0;
      case 'authorizations':
        final grants = OwnerAuthorizations(manager);
        for (final p in config.projects) {
          if (project != null && p.id != project) continue;
          stdout.writeln(
            '${p.id}:\n${encoder.convert(grants.forProject(p.id))}',
          );
        }
        return 0;
      case 'authorize' || 'revoke-authorization':
        if (project == null) {
          stderr.writeln('decisions $sub needs --project <id>.');
          return 64;
        }
        final grants = OwnerAuthorizations(manager);
        const local = {'channel': 'local_cli'};
        if (sub == 'revoke-authorization') {
          stdout.writeln(
            encoder.convert(
              grants.revoke(
                project,
                args.option('id') ?? '',
                userRequest: args.option('request') ?? '',
                caller: local,
                by: 'the owner on the Mac (./bridge decisions revoke-authorization)',
              ),
            ),
          );
          return 0;
        }
        final auto = File('${config.stateDir}/automation/$project.json');
        final planned = !auto.existsSync()
            ? const {}
            : ((jsonDecode(auto.readAsStringSync()) as Map)['planned']
                      as Map?) ??
                  const {};
        // A launched plan is still the same plan: approving it again with the
        // same words is identical; with changed words, a new version.
        final forPlan = const {
          'planned',
          'launched',
        }.contains(planned['status']);
        stdout.writeln(
          encoder.convert(
            grants.grant(
              project,
              operations: {
                for (final o in (args.option('operations') ?? '').split(','))
                  if (o.trim().isNotEmpty) o.trim(),
              },
              scope: args.option('scope') ?? '',
              userRequest: args.option('request') ?? '',
              caller: local,
              by: 'the owner on the Mac (./bridge decisions authorize)',
              planSha: forPlan ? planned['sha256'] as String? : null,
              objective: forPlan ? planned['objective'] as String? : null,
              target: forPlan ? _plannedTarget(planned) : null,
            ),
          ),
        );
        return 0;
      case 'backfill-state':
        // Migration: the stored state of decisions an owner authorization
        // already covers (stored as pending) follows that authorization. State
        // and reason text only; idempotent; --dry-run only reports.
        if (project == null) {
          stderr.writeln('decisions backfill-state needs --project <id>.');
          return 64;
        }
        stdout.writeln(
          encoder.convert(
            decisions.backfillAuthorizedState(
              project,
              dryRun: args.flag('dry-run'),
            ),
          ),
        );
        return 0;
      case 'close' || 'close-all':
        // "No longer needed" on the Mac: the same record, version and confirmation checks as the Monitor
        // (OwnerDecisionCenter.submit / closeAll). Two steps: without --confirm it only lists what would be closed
        // (and the version to confirm); with --confirm <version> it closes exactly that. Authorizes and starts
        // nothing; the record is kept.
        if (project == null) {
          stderr.writeln('decisions $sub needs --project <id>.');
          return 64;
        }
        final center = OwnerDecisionCenter(decisions);
        const owner = {'channel': 'local_cli'};
        final confirm = args.option('confirm');
        if (sub == 'close-all') {
          final preview = center.closeAllPreview(project);
          if (confirm == null) {
            stdout.writeln(encoder.convert(preview));
            stdout.writeln(
              'Nothing was closed. To close exactly this list: '
              './bridge decisions close-all --project $project --confirm ${preview['version']} [--reason "…"]',
            );
            return 0;
          }
          stdout.writeln(
            encoder.convert(
              center.closeAll(
                project,
                expectedVersion: confirm,
                confirmation: '${preview['confirmation']}',
                caller: owner,
                source: 'local_cli',
                requestId: args.option('request-id'),
                reason: args.option('reason'),
              ),
            ),
          );
          return 0;
        }
        final closeId = args.option('id');
        if (closeId == null) {
          stderr.writeln('decisions close needs --project <id> and --id <decision>.');
          return 64;
        }
        final current = center.get(project, closeId);
        final offered = (current?['actions'] as List? ?? const [])
            .cast<Map>()
            .where((a) => a['outcome'] == 'close')
            .firstOrNull;
        if (current == null || offered == null) {
          stderr.writeln('$closeId is not open or does not offer "no longer needed".');
          return 2;
        }
        if (confirm == null) {
          stdout.writeln(
            encoder.convert({
              'id': closeId,
              'title': current['title'],
              'version': current['version'],
              'confirmation': offered['confirmation'],
            }),
          );
          stdout.writeln(
            'Nothing was closed. To close it: ./bridge decisions close --project $project --id $closeId '
            '--confirm ${current['version']} [--reason "…"]',
          );
          return 0;
        }
        stdout.writeln(
          encoder.convert(
            center.submit(
              project,
              closeId,
              outcome: 'close',
              expectedVersion: confirm,
              confirmation: '${offered['confirmation']}',
              userRequest: 'Confirmed on the Mac: ${offered['confirmation']}',
              caller: owner,
              source: 'local_cli',
              requestId: args.option('request-id'),
              comment: args.option('reason'),
            ),
          ),
        );
        return 0;
      case 'decide' || 'cancel' || 'cover':
        final id = args.option('id');
        if (project == null || id == null) {
          stderr.writeln(
            'decisions $sub needs --project <id> and --id <decision>.',
          );
          return 64;
        }
        decisions.forProject(project); // Raise decisions of current reviews.
        final Object result = switch (sub) {
          'cover' => decisions.applyStandingAuthorization(
            project,
            id,
            category: args.option('category') ?? '',
            reason: args.option('reason') ?? '',
            by: 'local CLI on the Mac (./bridge decisions cover)',
          ),
          'decide' => decisions.decideByUser(
            project,
            id,
            userRequest: args.option('request') ?? '',
            by: 'the owner on the Mac (./bridge decisions decide)',
            decision: args.option('decision'),
          ),
          _ => decisions.cancel(
            project,
            id,
            by: 'the owner on the Mac (./bridge decisions cancel)',
            reason: args.option('reason'),
          ),
        };
        stdout.writeln(encoder.convert(result));
        final now = decisions
            .forProject(project)
            .where((d) => d['id'] == id)
            .firstOrNull;
        stdout.writeln(
          '$id: ${now?['state']}${now?['unresolved'] == null ? '' : ' — ${now!['unresolved']}'}',
        );
        return 0;
    }
  } on ArgumentError catch (e) {
    stderr.writeln(e.message);
    return 64;
  } on StateError catch (e) {
    stderr.writeln(e.message);
    return 2;
  } on DecisionConflict catch (e) {
    stderr.writeln('${e.message} Nothing was recorded.');
    return 2;
  } finally {
    manager.dispose();
  }
  stderr.writeln(
    'Use: decisions status|decide|cancel|close|close-all|cover|authorize|'
    'revoke-authorization|authorizations',
  );
  return 64;
}

int _batch(BridgeConfig config, _Args args) {
  final manager = ExecutionManager(config);
  CompletionStore? store;
  Map<String, Object?>? record(Execution e) => store?.read(e);
  final batches = BatchStore(manager, reviewOf: record, factsOf: record);
  store = CompletionStore(manager, facts: (_) async => const {});
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final project = args.option('project');
  final encoder = const JsonEncoder.withIndent('  ');
  switch (sub) {
    case 'start':
      if (project == null) {
        stderr.writeln('batch start needs --project <id>.');
        return 64;
      }
      if (args.option('total-minutes') != null ||
          args.flag('continue-on-unresolved')) {
        stderr.writeln(
          '--total-minutes and --continue-on-unresolved were removed by the '
          'owner\'s decision (2026-10-27): a batch ends when its cycles are '
          'done, and failures are corrected, not stopped on.',
        );
        return 64;
      }
      try {
        final b = batches.start(
          project,
          maxCycles: int.tryParse(args.option('cycles') ?? '') ?? 3,
          cycleMinutes: int.tryParse(args.option('cycle-minutes') ?? '') ?? 90,
        );
        stdout
          ..writeln('Approved a batch for $project:')
          ..writeln(encoder.convert(batches.describe(b)))
          ..writeln(
            'ChatGPT may now run up to ${b.maxCycles} cycles, each after it '
            'records a review of the previous one. Nothing starts until you '
            'ask ChatGPT to continue.',
          );
        return 0;
      } on ArgumentError catch (e) {
        stderr.writeln(e.message);
        return 64;
      }
    case 'end':
      if (project == null) {
        stderr.writeln('batch end needs --project <id>.');
        return 64;
      }
      batches.end(project);
      stdout.writeln(
        'Batch for $project ended. run_claude_task works as before '
        '(one task at a time, no batch limits).',
      );
      return 0;
    case 'status':
      for (final p in config.projects) {
        if (project != null && p.id != project) continue;
        final b = batches.read(p.id);
        stdout.writeln(
          b == null
              ? '${p.id}: no batch (normal mode)'
              : '${p.id}:\n${encoder.convert(batches.describe(b))}',
        );
      }
      return 0;
  }
  stderr.writeln('Use: batch start|status|end');
  return 64;
}

Future<int> _openMonitor(
  BridgeConfig config, {
  required bool printOnly,
  String? execution,
}) async {
  // The permanent local URL: no login link, nothing expires.
  final url =
      'http://127.0.0.1:${config.port}/monitor'
      '${execution == null ? '' : '#exec=$execution'}';
  if (printOnly) {
    stdout.writeln(url);
    return 0;
  }
  if (_runningPid(config) == null) {
    stderr.writeln('The bridge is not running. Start it with ./bridge up');
    return 1;
  }
  final r = await Process.run('open', [url]);
  if (r.exitCode != 0) {
    stderr.writeln('Could not open a browser; open this address:');
    stdout.writeln(url);
    return 1;
  }
  stdout.writeln('Opened $url (bookmark it: it always works on this Mac).');
  return 0;
}

/// The Flutter Monitor build, `web/monitor_flutter` next to `bin/` (dart run)
/// or `build/` (compiled binary). `dart run tool/build_monitor.dart` (or
/// `./bridge check`, `serve` and `up`) creates it.
String _webRoot() {
  final script = File.fromUri(Platform.script);
  return '${script.parent.parent.path}/web/monitor_flutter';
}

/// The HTML Monitor, `web/monitor`, served at `/monitor/html/` (no build step).
String _htmlRoot() {
  final script = File.fromUri(Platform.script);
  return '${script.parent.parent.path}/web/monitor';
}

/// `./bridge tunnel setup | verify | use named|quick | retire-quick`.
Future<int> _tunnel(BridgeConfig config, _Args args) async {
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final path = _configPath(args);
  final raw = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  final tunnelJson = (raw['tunnel'] as Map?)?.cast<String, dynamic>() ?? {};
  final named = TunnelSettings.parse({
    ...tunnelJson,
    'mode': 'named',
  }, port: config.port);
  switch (sub) {
    case 'status':
      final st = await SystemStatus.collect(
        config,
        launchd: _launchd(config, args),
      );
      for (final (k, v) in st.lines) {
        if (const {
          'Cloudflare tunnel',
          'Named tunnel',
          'Public HTTPS',
          'Authentication',
          'Tunnel',
          'Temporary tunnel',
          'ChatGPT authentication',
          'ChatGPT connection',
        }.contains(k)) {
          stdout.writeln('  $k: $v');
        }
      }
      return st.exitCode;
    case 'setup':
      return _tunnelSetup(config, args, path, raw, tunnelJson);
    case 'verify':
      return _tunnelVerify(config, named);
    case 'use':
      final mode = args.positional.length > 2 ? args.positional[2] : null;
      if (mode != 'named' && mode != 'quick' && mode != 'none') {
        stderr.writeln('Use: ./bridge tunnel use named|quick|none');
        return 64;
      }
      if (mode == 'named' && named.problem != null) {
        stderr.writeln(
          'The named tunnel is not configured: ${named.problem}. See ./bridge tunnel setup.',
        );
        return 78;
      }
      if (mode == 'named' && !File(named.named!.credentialsFile).existsSync()) {
        stderr.writeln(
          'Credentials file ${named.named!.credentialsFile} is missing; see ./bridge tunnel setup.',
        );
        return 78;
      }
      raw['tunnel'] = {...tunnelJson, 'mode': mode};
      File(path).writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(raw)}\n',
      );
      stdout.writeln(
        'Config: tunnel.mode = $mode. ${mode == 'none'
            ? 'No Cloudflare tunnel runs (rollback: ./bridge tunnel use quick).'
            : mode == 'named'
            ? 'The temporary tunnel keeps running until ./bridge tunnel retire-quick, so ChatGPT stays connected while you update the connector to ${named.stableUrl}/mcp.'
            : 'Rollback: a NEW temporary URL will be generated; update the ChatGPT connector to it.'}',
      );
      if (_launchd(config, args).state(serverService).loaded) {
        return _restart(BridgeConfig.load(path), args);
      }
      stdout.writeln('Apply it with ./bridge restart (or ./bridge up).');
      return 0;
    case 'retire-quick':
      final pid = TunnelManager.retireLegacy(config.stateDir);
      stdout.writeln(
        pid == null
            ? 'No temporary tunnel is kept running.'
            : 'Stopped the temporary tunnel (pid $pid). Its URL no longer works.',
      );
      return 0;
  }
  stderr.writeln(
    'Use: ./bridge tunnel status|setup|verify|use named|quick|retire-quick',
  );
  return 64;
}

/// Prints the exact steps for a named tunnel, checks what can be checked
/// without changing anything, and — only with --run, in a terminal, after
/// a yes for each step — runs the Cloudflare commands as the user.
Future<int> _tunnelSetup(
  BridgeConfig config,
  _Args args,
  String path,
  Map<String, dynamic> raw,
  Map<String, dynamic> tunnelJson,
) async {
  final existing = (tunnelJson['named'] as Map?)?.cast<String, dynamic>() ?? {};
  final host =
      (args.option('hostname') ?? existing['hostname'] as String? ?? '')
          .toLowerCase();
  final name =
      args.option('name') ?? existing['tunnel'] as String? ?? 'ai-bridge';
  if (host.isEmpty) {
    stderr.writeln(
      'Use: ./bridge tunnel setup --hostname ai-bridge.example.com [--name ai-bridge] [--run]',
    );
    return 64;
  }
  final ns = await nameServers(host);
  final onCloudflare =
      ns?.every((s) => s.contains('.ns.cloudflare.com')) ?? false;
  final cert = File(
    '${Platform.environment['HOME']}/.cloudflared/cert.pem',
  ).existsSync();
  stdout.writeln('''
Named Cloudflare tunnel for https://$host/mcp

Checks (read-only):
  DNS of the domain: ${ns == null ? 'could not be looked up' : ns.join(', ')} ${onCloudflare ? '(Cloudflare: OK)' : '(NOT Cloudflare)'}
  cloudflared login: ${cert ? 'done' : 'not yet'}

Steps (each changes your Cloudflare account; run them yourself, or use --run):
  ${onCloudflare ? '(done) ' : ''}0. The domain must be a zone in your Cloudflare account: add it in the
     Cloudflare dashboard (free plan), review the imported DNS records, then
     set the two name servers Cloudflare shows at your registrar.
  1. cloudflared tunnel login            (browser: pick the zone; writes ~/.cloudflared/cert.pem)
  2. cloudflared tunnel create $name     (writes ~/.cloudflared/<uuid>.json, kept private)
  3. cloudflared tunnel route dns $name $host
  4. ./bridge tunnel verify              (runs it temporarily; ChatGPT keeps the current URL)
  5. ./bridge tunnel use named           (switches and restarts; the old URL keeps working)
  6. In ChatGPT (Settings → Plugins; a plugin's URL cannot be edited), create
     a new plugin "AI Bridge" with URL https://$host/mcp, OAuth
     (it asks for your owner passphrase once); check it with a read-only call
  7. Only then remove older bridge plugins that point at other URLs
  8. ./bridge tunnel retire-quick        (after ChatGPT works on the new URL)
Rollback at any time: ./bridge tunnel use quick
''');
  if (!args.flag('run')) return onCloudflare ? 0 : 2;
  if (!stdin.hasTerminal) {
    stderr.writeln('--run asks before each step; run it in a terminal.');
    return 64;
  }
  if (!onCloudflare) {
    stderr.writeln(
      'Stopped: $host is not in a Cloudflare-managed zone (step 0 first).',
    );
    return 2;
  }
  bool yes(String q) {
    stdout.write('$q [y/N] ');
    return (stdin.readLineSync() ?? '').trim().toLowerCase() == 'y';
  }

  Future<bool> run(List<String> cmd) async {
    final p = await Process.start(
      cmd.first,
      cmd.sublist(1),
      mode: ProcessStartMode.inheritStdio,
    );
    return await p.exitCode == 0;
  }

  if (!cert &&
      (!yes('Run "cloudflared tunnel login"?') ||
          !await run(['cloudflared', 'tunnel', 'login']))) {
    return 1;
  }
  if (!yes('Create tunnel "$name" in your Cloudflare account?')) return 1;
  final created = await Process.run('cloudflared', [
    'tunnel',
    'create',
    '--output',
    'json',
    name,
  ]);
  if (created.exitCode != 0) {
    stderr.writeln(
      'cloudflared tunnel create failed: ${redact('${created.stderr}')}',
    );
    return 1;
  }
  final id = (jsonDecode('${created.stdout}') as Map)['id'] as String;
  final creds = '${Platform.environment['HOME']}/.cloudflared/$id.json';
  Process.runSync('chmod', ['600', creds]);
  if (!yes('Route DNS $host to the tunnel (creates a CNAME in your zone)?') ||
      !await run(['cloudflared', 'tunnel', 'route', 'dns', id, host])) {
    return 1;
  }
  raw['tunnel'] = {
    ...tunnelJson,
    'mode': tunnelJson['mode'] ?? 'quick',
    'named': {
      ...?(tunnelJson['named'] as Map?)?.cast<String, dynamic>(),
      'hostname': host,
      'tunnel': id,
      'credentials_file': '~/.cloudflared/$id.json',
    },
  };
  File(
    path,
  ).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(raw)}\n');
  stdout.writeln('Config updated (tunnel.named). Next: ./bridge tunnel verify');
  return 0;
}

/// Runs the named tunnel temporarily (unless it already serves the
/// bridge) and checks it end to end through the public hostname: HTTPS,
/// the bridge's health, OAuth discovery, MCP refusing unauthenticated
/// calls, and the dashboard staying local. Changes nothing.
Future<int> _tunnelVerify(BridgeConfig config, TunnelSettings named) async {
  if (named.problem != null) {
    stderr.writeln(
      'Named tunnel not configured: ${named.problem}. See ./bridge tunnel setup.',
    );
    return 78;
  }
  final n = named.named!;
  if (!File(n.credentialsFile).existsSync()) {
    stderr.writeln(
      'Credentials file ${n.credentialsFile} is missing. See ./bridge tunnel setup.',
    );
    return 78;
  }
  if (!await _healthy(config)) {
    stderr.writeln(
      'The bridge server is not running locally; start it first (./bridge up).',
    );
    return 1;
  }
  Process? temp;
  final running =
      config.tunnel.mode == TunnelMode.named &&
      await TunnelManager.runningPid(config) != null;
  if (!running) {
    final dir = Directory('${config.stateDir}/cloudflared')
      ..createSync(recursive: true);
    final yml = File('${dir.path}/verify.yml')
      ..writeAsStringSync(named.yaml(config.port));
    Process.runSync('chmod', ['600', yml.path]);
    final metrics = '127.0.0.1:${config.port + 13450}';
    stdout.writeln(
      'Starting the named tunnel temporarily (the current tunnel keeps serving ChatGPT)…',
    );
    temp = await Process.start(n.cloudflared, [
      'tunnel',
      '--no-autoupdate',
      '--metrics',
      metrics,
      '--config',
      yml.path,
      'run',
    ]);
    temp.stdout.drain<void>();
    temp.stderr.drain<void>();
    var ready = false;
    for (var i = 0; i < 40 && !ready; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 750));
      ready = await TunnelManager.readyCheck(metrics);
    }
    stdout.writeln(
      '  ${ready ? 'PASS' : 'FAIL'}  cloudflared connected to Cloudflare',
    );
    if (!ready) {
      temp.kill();
      stderr.writeln(
        'cloudflared did not connect; check the credentials and the tunnel in Cloudflare.',
      );
      return 1;
    }
  }
  final url = 'https://${n.hostname}';
  var failed = 0;
  void check(String what, bool ok, String detail) {
    if (!ok) failed++;
    stdout.writeln('  ${ok ? 'PASS' : 'FAIL'}  $what: $detail');
  }

  // Cloudflare may need a few seconds to route a fresh connection.
  var health = (null as int?, '');
  for (var i = 0; i < 10; i++) {
    health = await httpProbe('GET', '$url/healthz');
    if (health.$1 == 200) break;
    await Future<void>.delayed(const Duration(seconds: 2));
  }
  check(
    'HTTPS and bridge health',
    health.$1 == 200,
    '$url/healthz → ${health.$1 ?? 'no answer'}',
  );
  final meta = await httpProbe(
    'GET',
    '$url/.well-known/oauth-protected-resource',
  );
  check(
    'OAuth discovery uses the stable hostname',
    meta.$1 == 200 && meta.$2.contains(url),
    'HTTP ${meta.$1 ?? '-'}',
  );
  final unauth = await httpProbe('POST', '$url/mcp');
  check(
    'MCP rejects unauthenticated calls',
    unauth.$1 == 401,
    'HTTP ${unauth.$1 ?? '-'}',
  );
  final forged = await HttpClient()
      .postUrl(Uri.parse('$url/mcp'))
      .then((r) {
        r.headers.set('Authorization', 'Bearer not-a-real-token');
        r.headers.contentType = ContentType.json;
        r.write('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
        return r.close();
      })
      .then((r) => r.statusCode)
      .catchError((Object _) => -1);
  check('MCP rejects an invalid token', forged == 401, 'HTTP $forged');
  final dash = await httpProbe('GET', '$url/monitor');
  check(
    'Dashboard is not exposed publicly',
    dash.$1 != 200,
    'HTTP ${dash.$1 ?? '-'}',
  );
  temp?.kill();
  stdout.writeln(
    failed == 0
        ? '\nVERIFIED: $url/mcp works and requires authentication. Next: ./bridge tunnel use named'
        : '\nNOT VERIFIED ($failed check(s) failed). Nothing was switched.',
  );
  return failed == 0 ? 0 : 1;
}

/// `./bridge relay status | setup | verify | use ssh_vps|none`.
Future<int> _relayCli(BridgeConfig config, _Args args) async {
  final sub = args.positional.length > 1 ? args.positional[1] : 'status';
  final path = _configPath(args);
  final raw = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  final relayJson = (raw['relay'] as Map?)?.cast<String, dynamic>() ?? {};
  switch (sub) {
    case 'status':
      final st = await SystemStatus.collect(
        config,
        launchd: _launchd(config, args),
      );
      for (final (k, v) in st.lines) {
        if (const {
          'VPS relay',
          'Public HTTPS',
          'Authentication',
          'ChatGPT authentication',
          'ChatGPT connection',
          'Bridge server',
          'MCP endpoint',
        }.contains(k)) {
          stdout.writeln('  $k: $v');
        }
      }
      for (final p in st.problems.where(
        (p) =>
            p.message.contains('relay') ||
            p.message.contains(
              config.relay.hostname.isEmpty ? '\u0000' : config.relay.hostname,
            ),
      )) {
        stdout.writeln('  - ${p.message}\n    Fix: ${p.fix}');
      }
      return st.exitCode;
    case 'setup':
      return _relaySetup(config, args, path, raw, relayJson);
    case 'verify':
      return _relayVerify(config);
    case 'use':
      final mode = args.positional.length > 2 ? args.positional[2] : null;
      if (mode != 'ssh_vps' && mode != 'none') {
        stderr.writeln('Use: ./bridge relay use ssh_vps|none');
        return 64;
      }
      final next = RelaySettings.parse({
        ...relayJson,
        'mode': mode,
      }, port: config.port);
      if (mode == 'ssh_vps' && next.problem != null) {
        stderr.writeln(
          'The relay is not configured: ${next.problem}. Run ./bridge relay setup first.',
        );
        return 78;
      }
      raw['relay'] = {...relayJson, 'mode': mode};
      File(path).writeAsStringSync(
        '${const JsonEncoder.withIndent('  ').convert(raw)}\n',
      );
      stdout.writeln(
        mode == 'ssh_vps'
            ? 'Config: relay.mode = ssh_vps (${next.url}/mcp). The Cloudflare tunnel setting is unchanged and stays available as a rollback.'
            : 'Config: relay.mode = none. The relay closes on the restart; the tunnel setting is unchanged.',
      );
      if (_launchd(config, args).state(serverService).loaded) {
        return _restart(BridgeConfig.load(path), args);
      }
      stdout.writeln('Apply it with ./bridge up (or ./bridge restart).');
      return 0;
  }
  stderr.writeln('Use: ./bridge relay status|setup|verify|use ssh_vps|none');
  return 64;
}

/// Prepares everything local for the VPS relay and renders the VPS-side
/// files; changes nothing on the VPS or in DNS.
Future<int> _relaySetup(
  BridgeConfig config,
  _Args args,
  String path,
  Map<String, dynamic> raw,
  Map<String, dynamic> relayJson,
) async {
  final home = Platform.environment['HOME'] ?? '';
  final merged = <String, dynamic>{
    'mode': relayJson['mode'] ?? 'none',
    'hostname': args.option('hostname') ?? relayJson['hostname'],
    'ssh_host': args.option('ssh-host') ?? relayJson['ssh_host'],
    'ssh_user':
        args.option('ssh-user') ?? relayJson['ssh_user'] ?? 'bridge-relay',
    'ssh_port':
        int.tryParse(args.option('ssh-port') ?? '') ??
        relayJson['ssh_port'] ??
        22,
    'identity_file': relayJson['identity_file'] ?? '~/.ssh/claude_bridge_relay',
    'remote_port':
        int.tryParse(args.option('remote-port') ?? '') ??
        relayJson['remote_port'] ??
        18787,
    'local_port': relayJson['local_port'] ?? config.port + 1,
    'remote_monitor': relayJson['remote_monitor'] == true,
  };
  final r = RelaySettings.parse({
    ...merged,
    'mode': 'ssh_vps',
  }, port: config.port);
  if (r.problem != null) {
    stderr.writeln(
      '${r.problem}.\nUse: ./bridge relay setup --hostname <name> --ssh-host <vps ip or host> [--ssh-user bridge-relay] [--remote-port 18787]',
    );
    return 64;
  }
  final dir = Directory('${config.stateDir}/relay')
    ..createSync(recursive: true);
  // 1. A dedicated key for the relay only (never the admin key).
  final key = File(r.identityFile);
  if (!key.existsSync()) {
    final g = Process.runSync('ssh-keygen', [
      '-q',
      '-t',
      'ed25519',
      '-N',
      '',
      '-C',
      'ai-bridge-relay',
      '-f',
      key.path,
    ]);
    if (g.exitCode != 0) {
      stderr.writeln('ssh-keygen failed: ${g.stderr}');
      return 1;
    }
    stdout.writeln(
      'Created the dedicated relay key ${r.identityFile} (private, outside the repository).',
    );
  } else {
    stdout.writeln('Using the existing relay key ${r.identityFile}.');
  }
  Process.runSync('chmod', ['600', key.path]);
  final pub = File('${key.path}.pub').readAsStringSync().trim();
  // 2. Pin the VPS host key from the user's known_hosts (never trust on
  // first use silently).
  final kh = File(r.knownHosts(config.stateDir));
  final hostId = r.sshPort == 22 ? r.sshHost : '[${r.sshHost}]:${r.sshPort}';
  final known = Process.runSync('ssh-keygen', [
    '-F',
    hostId,
    '-f',
    '$home/.ssh/known_hosts',
  ]);
  final lines = '${known.stdout}'
      .split('\n')
      .where((l) => l.isNotEmpty && !l.startsWith('#'))
      .toList();
  if (lines.isEmpty) {
    stderr.writeln(
      'The VPS host key for $hostId is not in ~/.ssh/known_hosts. Connect once '
      'with your admin account (ssh root@${r.sshHost}), verify the fingerprint '
      'with your provider, then run this again.',
    );
    return 2;
  }
  kh.writeAsStringSync('${lines.join('\n')}\n');
  stdout.writeln('Pinned the VPS host key ($hostId) in ${kh.path}.');
  // 3. The VPS side, rendered for review.
  File('${dir.path}/vps_setup.sh').writeAsStringSync(vpsSetupScript(r, pub));
  File('${dir.path}/vps_rollback.sh').writeAsStringSync(vpsRollbackScript(r));
  File('${dir.path}/ai-bridge.caddy').writeAsStringSync(caddySite(r));
  File(
    '${dir.path}/60-ai-bridge-relay.conf',
  ).writeAsStringSync(sshdDropIn(r));
  raw['relay'] = merged;
  File(
    path,
  ).writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(raw)}\n');
  final label = r.hostname.split('.').first;
  stdout.writeln('''

Prepared (nothing changed on the VPS or in DNS):
  ${dir.path}/vps_setup.sh       (review; run as root on the VPS)
  ${dir.path}/vps_rollback.sh
  ${dir.path}/ai-bridge.caddy
  ${dir.path}/60-ai-bridge-relay.conf
  config: relay (mode ${merged['mode']})

Activation:
  1. Porkbun DNS for ${r.hostname.substring(label.length + 1)}: add ONE record
       Type A   Host $label   Answer ${r.sshHost}   TTL 600
  2. On the VPS (as root, after reviewing the script):
       scp ${dir.path}/vps_setup.sh root@${r.sshHost}:/root/ai-bridge-vps_setup.sh
       ssh root@${r.sshHost} bash /root/ai-bridge-vps_setup.sh
  3. ./bridge relay use ssh_vps      (restarts; the Cloudflare tunnel stays as rollback)
  4. ./bridge relay verify
  5. ChatGPT → Settings → Plugins → create "AI Bridge",
     URL ${r.url}/mcp, OAuth (owner passphrase once); try a read-only call.
  6. After it works and you approve: remove older bridge plugins,
     then ./bridge tunnel use none (or keep it as a fallback).
Rollback: ./bridge relay use none; on the VPS: bash vps_rollback.sh''');
  return 0;
}

/// End-to-end checks through the public hostname; changes nothing.
Future<int> _relayVerify(BridgeConfig config) async {
  final r = config.relay;
  if (!r.enabled) {
    stderr.writeln(
      'The relay is not enabled (${r.problem ?? 'relay.mode is not ssh_vps'}).',
    );
    return 78;
  }
  final local = await httpProbe(
    'GET',
    'http://127.0.0.1:${config.port}/healthz/detail',
  );
  if (local.$1 != 200) {
    stderr.writeln('The bridge is not running locally (./bridge up).');
    return 1;
  }
  final instance = (jsonDecode(local.$2) as Map)['instance'];
  var failed = 0;
  void check(String what, bool ok, String detail) {
    if (!ok) failed++;
    stdout.writeln('  ${ok ? 'PASS' : 'FAIL'}  $what: $detail');
  }

  final pid = await RelayManager.runningPid(config);
  check(
    'SSH reverse tunnel running',
    pid != null,
    pid == null ? 'not running (./bridge logs relay)' : 'pid $pid',
  );
  final resolves = await dnsResolves(r.hostname);
  final addrs = resolves
      ? (await InternetAddress.lookup(
          r.hostname,
        )).map((a) => a.address).join(', ')
      : '';
  check(
    'DNS',
    resolves,
    resolves ? '${r.hostname} → $addrs' : '${r.hostname} does not resolve',
  );
  if (!resolves) return 1;
  final h = await httpProbe('GET', '${r.url}/healthz');
  var mine = false;
  try {
    final j = jsonDecode(h.$2) as Map;
    mine = h.$1 == 200 && j['via'] == 'relay' && j['instance'] == instance;
  } catch (_) {}
  check(
    'HTTPS end to end (Caddy → VPS loopback → tunnel → this bridge)',
    mine,
    'HTTP ${h.$1 ?? '-'}',
  );
  final meta = await httpProbe(
    'GET',
    '${r.url}/.well-known/oauth-protected-resource',
  );
  check(
    'OAuth discovery uses the fixed hostname',
    meta.$1 == 200 && meta.$2.contains(r.url),
    'HTTP ${meta.$1 ?? '-'}',
  );
  final as = await httpProbe(
    'GET',
    '${r.url}/.well-known/oauth-authorization-server',
  );
  check(
    'OAuth authorization metadata',
    as.$1 == 200 && as.$2.contains('${r.url}/oauth/authorize'),
    'HTTP ${as.$1 ?? '-'}',
  );
  final unauth = await httpProbe('POST', '${r.url}/mcp');
  check(
    'MCP rejects unauthenticated calls',
    unauth.$1 == 401,
    'HTTP ${unauth.$1 ?? '-'}',
  );
  final forged = await HttpClient()
      .postUrl(Uri.parse('${r.url}/mcp'))
      .then((q) {
        q.headers.set('Authorization', 'Bearer not-a-real-token');
        q.headers.contentType = ContentType.json;
        q.write('{"jsonrpc":"2.0","id":1,"method":"tools/list"}');
        return q.close();
      })
      .then((s) => s.statusCode)
      .catchError((Object _) => -1);
  check('MCP rejects an invalid token', forged == 401, 'HTTP $forged');
  for (final p in [
    if (!r.remoteMonitor) ...['/monitor', '/monitor/api/overview'],
    '/healthz/detail',
    '/anything-else',
  ]) {
    final x = await httpProbe('GET', '${r.url}$p');
    check('Not exposed: $p', x.$1 == 404, 'HTTP ${x.$1 ?? '-'}');
  }
  if (r.remoteMonitor) {
    // Signed-in remote dashboard: nothing without a session.
    // The probe follows the redirect, so it lands on the sign-in form.
    final page = await httpProbe('GET', '${r.url}/monitor');
    check(
      'Remote dashboard asks for sign-in',
      page.$1 == 200 && page.$2.contains('name="passphrase"'),
      'HTTP ${page.$1 ?? '-'}',
    );
    final login = await httpProbe('GET', '${r.url}/monitor/login');
    check(
      'Remote dashboard sign-in page',
      login.$1 == 200 && login.$2.contains('name="passphrase"'),
      'HTTP ${login.$1 ?? '-'}',
    );
    for (final p in [
      '/monitor/api/overview',
      '/monitor/api/bridge-events',
      '/monitor/main.dart.js',
    ]) {
      final x = await httpProbe('GET', '${r.url}$p');
      check('Needs sign-in: $p', x.$1 == 401, 'HTTP ${x.$1 ?? '-'}');
    }
  }
  stdout.writeln(
    failed == 0
        ? '\nVERIFIED: ${r.url}/mcp reaches this bridge and requires authentication. Next: create the "AI Bridge" plugin in ChatGPT with this URL.'
        : '\nNOT VERIFIED ($failed check(s) failed).',
  );
  return failed == 0 ? 0 : 1;
}

/// The protected target the planned assignment declared, if any.
String? _plannedTarget(Map planned) {
  final scope = planned['scope'];
  return scope is Map ? scope['protected_target'] as String? : null;
}

/// After the evidence classifier changed the facts of a reviewed latest
/// execution (for example failures it once kept as unresolved are now
/// verified as corrected), the decision its reviewer made from the old
/// facts may no longer hold. When that changes the continuation from
/// blocked to eligible, the subscription's task is woken once more, under
/// a new event id per reclassification: once, never a replay, and only
/// while no successor exists and autonomy is enabled.
void _recontinueReclassified(
  BridgeConfig config,
  ExecutionManager executions,
  CompletionStore completions,
  McpEventOutbox outbox,
  AutomationControl automation,
) {
  for (final p in config.activeProjects) {
    if (executions.activeFor(p.id) != null) continue;
    final cont = automation.continuation.evaluate(p.id);
    if (cont == null || !cont.authorized) continue;
    final e = cont.predecessor;
    final r = completions.read(e) ?? const {};
    final changes = (r['reclassifications'] as List?) ?? const [];
    final sent = outbox.read(continuationEventIdFor(e.id));
    if (changes.isEmpty || sent == null) continue;
    final last = '${(changes.last as Map)['at']}';
    if (last.compareTo('${sent['queued_at']}') <= 0) continue;
    final revision = changes.length;
    if (outbox.read(continuationEventIdFor(e.id, revision: revision)) != null) {
      continue;
    }
    log(
      'Continuation of ${e.id}: its evidence was reclassified after the '
      'reviewer decided; waking the reviewer once more.',
    );
    unawaited(outbox.enqueueContinuation(e, revision: revision));
  }
}
