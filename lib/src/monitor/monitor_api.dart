import '../review/lineage.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../execution/execution.dart';
import '../errors.dart';
import '../log.dart';
import '../mcp/control_tools.dart';
import '../review/completion_lifecycle.dart';
import '../review/event_timeline.dart';
import '../review/completion_events.dart';
import '../review/completion.dart';
import 'monitor_approvals.dart';
import 'monitor_subscriptions.dart';
import 'monitor_owner_actions.dart';
import '../projects/assignment_target.dart';
import 'monitor_artifacts.dart';
import 'monitor_diagnostics.dart';
import 'monitor_events.dart';
import 'evidence_reconciliation.dart' show completionSnapshotBasis;
import 'monitor_results.dart';
import 'monitor_state.dart';
import 'monitor_view_cache.dart';

/// Events replayed to a browser that connects without a Last-Event-ID.
const initialBacklog = 400;
const _heartbeat = Duration(seconds: 15);

/// Identifies this server process. With `generated_at` it orders two reads of the same state: a client discards an
/// overview built earlier than the one it already shows, and treats a new boot id as a restart (nothing is carried
/// over as live until the new process has answered).
final String _bootId = DateTime.now().toUtc().microsecondsSinceEpoch.toRadixString(36);

/// A counter of observed state changes in this process (every lifecycle, automation, approval, decision,
/// reconciliation, delivery and completion change bumps it). Every API response carries the value current when it was
/// built, so a client that issued several reads can see whether they describe one state or straddle a change, and can
/// order them. It restarts with the process; `boot_id` says which counting a value belongs to.
int _revision = 0;

/// Stamps a response with when, by which process, and at which state revision it was built.
Map<String, Object?> _stamped(Map<String, Object?> body) => {
  ...body,
  'generated_at': DateTime.now().toUtc().toIso8601String(),
  'boot_id': _bootId,
  'revision': _revision,
};

/// JSON and Server-Sent-Events endpoints under `/monitor/api/`. All are
/// read-only except the optional, confirmed stop action.
class MonitorApi {
  MonitorApi(
    this.service, {
    this.allowStop = false,
    this.allowLaunch = false,
    this.launch,
    this.diagnostics,
  }) : approvals = MonitorApprovals(
         service,
         ownerActions: MonitorOwnerActions(
           service,
           allowLaunch: allowLaunch,
           launch: launch,
         ),
       ) {
    approvals.views = views;
  }

  final MonitorService service;
  final MonitorApprovals approvals;

  final _watched = <String>{};
  final _watchSubs = <StreamSubscription<Object?>>[];

  /// One event per observed change (after [_revision] moved): open pages are
  /// updated from it, never from a timer.
  final _changes = StreamController<void>.broadcast();

  /// Views built once per revision and shared by every request and open page.
  late final ViewCache views = ViewCache(() => _revision);

  /// State that other processes write (`./bridge` commands, an owner editing a
  /// record): a change on disk counts like any other change. The handoff
  /// agent's own heartbeat files are not here; they are read fresh on every
  /// overview instead (see [MonitorService.liveOverview]).
  static const _externalState = {
    'autonomy',
    'automation',
    'decisions',
    'batches',
    'projects',
    'recovery',
  };

  void _changed() {
    _revision++;
    _changes.add(null);
  }

  void _watchStateFiles() {
    final root = service.manager.config.stateDir;
    Timer? soon;
    try {
      _watchSubs.add(
        Directory(root)
            .watch(recursive: true)
            .listen(
              (event) {
                final path = event.path.startsWith('$root/')
                    ? event.path.substring(root.length + 1)
                    : event.path;
                if (!_externalState.contains(path.split('/').first) ||
                    path.endsWith('.lock') ||
                    path.endsWith('.tmp')) {
                  return;
                }
                soon ??= Timer(const Duration(milliseconds: 300), () {
                  soon = null;
                  if (Platform.environment['BRIDGE_DEBUG_REV'] != null) {
                    log('revision ${_revision + 1} by state file $path');
                  }
                  _changed();
                });
              },
              onError: (Object e) =>
                  log('State files are no longer watched: $e'),
            ),
      );
    } on FileSystemException catch (e) {
      log(
        'State files are not watched (${e.message}); a change made by another process appears with the next Bridge change.',
      );
    }
  }

  /// Subscribes (once per source, as sources are attached after construction) to every change feed that can alter
  /// what a response contains, and counts them in [_revision].
  void _watchChanges() {
    void watch(String name, Stream<Object?>? s) {
      if (s == null || !_watched.add(name)) return;
      _watchSubs.add(s.listen((_) {
        _changed();
        if (Platform.environment['BRIDGE_DEBUG_REV'] != null) log('revision $_revision by $name');
      }));
    }

    if (_watched.add('state_files')) _watchStateFiles();

    watch('lifecycle', service.manager.lifecycleChanges);
    watch('agent_settings', service.manager.agents.settings.changes);
    watch('activity', service.activity?.updates);
    watch('automation', service.automation?.changes);
    watch('approvals', service.approvals?.changes);
    watch('decisions', service.approvals?.decisions.changes);
    watch('reconciler', service.reconciler?.changes);
    watch('outbox', service.mcpOutbox?.changes);
    watch('events', service.events?.changes);
    watch('completions', service.completions?.updates);
  }
  late final MonitorSubscriptions subscriptions = MonitorSubscriptions(service);
  final bool allowStop;
  final bool allowLaunch;

  /// Starts a task through `run_claude_task` itself, so every gate applies.
  final Future<Map<String, Object?>> Function(
    String projectId,
    Map<String, Object?> args,
  )?
  launch;
  final ConnectionDiagnostics? diagnostics;

  // Only these existing lifecycle controls are available to a verified remote owner.
  // Scope grants, event recovery and all other mutations retain their own gates.
  static bool isRemoteOwnerControl(String method, String path) =>
      method == 'POST' &&
      RegExp(
        r'^/monitor/api/(projects/[^/]+/(tasks|automation)|executions/[^/]+/stop)$',
      ).hasMatch(path);

  /// remoteRole is verified from the relay session, never supplied by the client.
  Future<void> handle(
    HttpRequest req, {
    bool readOnly = false,
    String? Function()? remoteRole,
  }) async {
    try {
      await _handle(req, readOnly: readOnly, remoteRole: remoteRole);
    } finally {
      // A write (an owner action, a stop, a setting) counts as a change even
      // when no store reported one, so the page's next read is never served a
      // view built before it.
      if (req.method != 'GET' && req.method != 'HEAD') _changed();
    }
  }

  Future<void> _handle(
    HttpRequest req, {
    bool readOnly = false,
    String? Function()? remoteRole,
  }) async {
    _watchChanges();
    final parts = req.uri.pathSegments.skip(2).toList(); // after monitor/api
    if (parts.length == 1 && parts[0] == 'overview' && req.method == 'GET') {
      return _json(
        req,
        200,
        _stamped(
          _overviewView(readOnly, role: readOnly ? remoteRole?.call() : 'owner'),
        ),
      );
    }
    if (parts.isNotEmpty && parts[0] == 'subscriptions') {
      return subscriptions.handle(
        req,
        parts,
        owner: !readOnly || remoteRole?.call() == 'owner',
      );
    }
    if (parts.isNotEmpty && parts[0] == 'approvals') {
      return approvals.handle(
        req,
        parts,
        remote: readOnly,
        owner: !readOnly || remoteRole?.call() == 'owner',
      );
    }
    if (readOnly && req.method != 'GET') {
      if (remoteRole?.call() != 'owner') {
        return _json(req, 403, {'error': 'owner_authentication_required'});
      }
      if (!isRemoteOwnerControl(req.method, req.uri.path)) {
        return _json(req, 403, {'error': 'read_only'});
      }
    }
    final q = req.uri.queryParameters;
    if (parts.length == 1 && parts[0] == 'diagnostics' && req.method == 'GET') {
      final d = diagnostics;
      return _json(
        req,
        200,
        d == null
            ? {'available': false}
            : await d.run(refreshPublic: q['refresh'] == '1'),
      );
    }
    if (parts.length == 1 &&
        parts[0] == 'bridge-events' &&
        req.method == 'GET') {
      return _bridgeEvents(req, readOnly, remoteRole: remoteRole);
    }
    if (parts.length == 3 &&
        parts[0] == 'projects' &&
        parts[2] == 'agents' &&
        req.method == 'GET' &&
        service.manager.config.activeProject(parts[1]) != null) {
      final project = service.manager.config.activeProject(parts[1])!;
      return _json(
        req,
        200,
        await service.manager.agents.describeProject(
          project,
          includeAuth: true,
        ),
      );
    }
    if (parts.length == 3 &&
        parts[0] == 'projects' &&
        parts[2] == 'summary' &&
        req.method == 'GET' &&
        service.summaries != null &&
        service.manager.config.activeProject(parts[1]) != null) {
      final head = service.summaries!.headOf(parts[1]);
      final now = head == null || isActive(head.state) ? null : await service.currentEvidence(head);
      return _json(req, 200, {
        ...service.summaries!.summary(parts[1], currentEvidence: now),
        'evidence_followup': head == null ? null : await service.evidenceFollowupState(head),
      });
    }
    if (parts.length == 3 &&
        parts[0] == 'projects' &&
        parts[2] == 'automation' &&
        service.automation != null &&
        service.manager.config.activeProject(parts[1]) != null) {
      if (req.method == 'GET') {
        // The repository check (git) only when the start-task view asks; git
        // has no change event, so that read is always fresh. The polled read
        // is the shared view of the current revision.
        final project = parts[1];
        final status = req.uri.queryParameters['repository'] == 'check'
            ? service.automation!.status(project)
            : views.sync(
                'automation|$project',
                () => service.automation!.status(project, repository: false),
              );
        // Read fresh (never from the shared view): the saved draft lives outside the automation state.
        final saved = await service.automation!.savedProposal(project);
        return _json(req, 200, saved == null ? status : {...status, 'saved_proposal': saved});
      }
      if (req.method == 'POST') {
        return _automation(req, parts[1], remote: readOnly);
      }
    }
    if (parts.length == 3 &&
        parts[0] == 'projects' &&
        parts[2] == 'tasks' &&
        req.method == 'POST' &&
        service.manager.config.activeProject(parts[1]) != null) {
      return _startTask(req, parts[1], remote: readOnly);
    }
    if (parts.length == 5 &&
        parts[0] == 'projects' &&
        parts[2] == 'events' &&
        parts[4] == 'retry' &&
        req.method == 'POST') {
      return readOnly
          ? _json(req, 403, {'error': 'read_only'})
          : _retryEvent(req, parts[1], parts[3]);
    }
    if (parts.length < 2 || parts[0] != 'executions') return _notFound(req);
    final e = service.execution(parts[1]);
    if (e == null) return _notFound(req);
    final action = parts.length > 2 ? parts[2] : '';
    final offset = int.tryParse(q['offset'] ?? '') ?? 0;
    switch ((req.method, action)) {
      case ('GET', ''):
        return _json(req, 200, await _summaryView(e));
      case ('GET', 'events'):
        final before = int.tryParse(q['before'] ?? '') ?? 1 << 62;
        final limit = (int.tryParse(q['limit'] ?? '') ?? 200).clamp(1, 500);
        final events = await service.tracker(e).before(before, limit: limit);
        return _json(req, 200, {
          'events': [for (final ev in events) ev.toJson()],
          'complete': events.length < limit,
        });
      case ('GET', 'files'):
        return _json(
          req,
          200,
          await service.files.changes(e, refresh: q['refresh'] == '1'),
        );
      case ('GET', 'diff'):
        return _json(req, 200, await service.files.diff(e, q['path'] ?? ''));
      case ('GET', 'results'):
        return _json(req, 200, await () async {
          final t = service.tracker(e);
          final ev = await service.evidence(e, t);
          final results = await finalResults(
            e: e,
            t: t,
            manager: service.manager,
            files: service.files,
            checks: ev.checks,
            problems: ev.problems,
          );
          return {...results, 'review': await _review(e)};
        }());
      case ('GET', 'prompt'):
        return _json(req, 200, ControlTools.currentPrompt(e));
      case ('GET', 'review'):
        return _json(
          req,
          200,
          isActive(e.state)
              ? await _review(e)
              : await views.get('review|${e.id}', () => _review(e)),
        );
      case ('GET', 'correction'):
        if (q['project'] != e.projectId) {
          return _json(req, 409, {
            'error': 'The execution does not belong to the selected project.',
          });
        }
        return _json(req, 200, _correction(e));
      case ('GET', 'artifact'):
        final page = readArtifact(e, q['name'] ?? '', offset);
        return page == null ? _notFound(req) : _json(req, 200, page);
      case ('GET', 'output'):
        final seq = int.tryParse(q['seq'] ?? '');
        final page = seq == null
            ? null
            : readToolOutput(service.tracker(e), seq, offset);
        return page == null ? _notFound(req) : _json(req, 200, page);
      case ('GET', 'stream'):
        return _stream(req, e);
      case ('POST', 'stop'):
        return _stop(req, e, remote: readOnly);
    }
    return _notFound(req);
  }

  /// ChatGPT review status, notification state and the evidence digest.
  Future<Map<String, Object?>> _review(Execution e) async {
    final currentNow = isActive(e.state) ? null : await service.currentEvidence(e);
    final record = service.completions?.read(e);
    final cont = service.automation?.continuation.evaluate(e.projectId);
    final current = cont?.predecessor.id == e.id;
    final successor = service.manager
        .recent(e.projectId, limit: 100000)
        .where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))
        .firstOrNull;
    return {
      'execution_id': e.id,
      'project': e.projectId,
      'engineering_outcome': engineeringOutcome(e, record ?? const {}),
      'outcome_facets': record == null
          ? null
          : outcomeFacets(e, record, continuation: current ? cont?.toJson() : null),
      'review_disposition': record?['review_disposition'],
      'change_scope': record?['change_scope'],
      'continuation': current ? cont?.toJson() : null,
      'post_review': current
          ? service.automation?.postReviewStatus(e.projectId)
          : null,
      'successor': successor == null
          ? null
          : {
              'id': successor.id,
              'lifecycle': successor.lifecycle,
              'held_reason': successor.heldReason,
            },
      'current_predecessor': current,
      'completion_lifecycle': isActive(e.state) || e.state != ExecutionState.completed || record == null
          ? null
          : completionLifecycle(
              latest: e,
              record: record,
              post: current ? service.automation?.postReviewStatus(e.projectId) : null,
              planned: service.automation?.read(e.projectId)['planned'] is Map ? service.automation!.read(e.projectId)['planned'] as Map : null,
              successor: successor,
              currentEvidence: currentNow,
            ),
      'timeline': isActive(e.state)
          ? null
          : eventTimeline(
              e: e,
              stateDir: service.manager.config.stateDir,
              projectName: service.manager.config.project(e.projectId)?.name ?? e.projectId,
              record: record,
              successors: service.manager.recent(e.projectId, limit: 100000).where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x)).toList()
                ..sort((a, b) => a.createdAt.compareTo(b.createdAt)),
              proposals: [
                if (service.automation?.read(e.projectId)['planned'] is Map) service.automation!.read(e.projectId)['planned'] as Map,
                ...(service.automation?.read(e.projectId)['proposal_history'] as List? ?? const []).whereType<Map>(),
              ],
            ),
      'status': isActive(e.state)
          ? 'not_finished'
          : (record?['review'] as Map?)?['status'] ?? 'not_reviewed',
      'decision': record?['review'],
      'requests': record?['review_requests'],
      'notification': record?['notification'],
      // Immutable completion snapshot, unchanged and labelled as history; the current reading is current_evidence.
      'verification': record?['verification'],
      'verification_basis': completionSnapshotBasis,
      'current_evidence': currentNow,
      // Open evidence items, verification follow-ups (planned, queued, running) and who acts next.
      'evidence_followup': await service.evidenceFollowupState(e),
      'completion_event': service.events?.read(eventIdFor(e.id)),
      'chatgpt_handoff': _jsonFile(
        '${service.manager.config.stateDir}/chatgpt_handoff/handoffs/${eventIdFor(e.id)}.json',
      ),
      'digest': service.reviewDigest == null || isActive(e.state)
          ? null
          : await service.reviewDigest!(e),
    };
  }

  /// Read-only correction context. MCP Events deliver completion events;
  /// there is no supported API here to invoke an existing ChatGPT task on
  /// demand. Never replay a reviewed event or claim generation occurred.
  Map<String, Object?> _correction(Execution e) {
    final a = service.automation;
    final cont = a?.continuation.evaluate(e.projectId);
    final record = service.completions?.read(e);
    final review = (record?['review'] as Map?) ?? const {};
    final p = service.manager.config.project(e.projectId)!;
    final plan = a?.read(e.projectId)['planned'] as Map?;
    final successor = service.manager
        .recent(e.projectId, limit: 50)
        .where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))
        .firstOrNull;
    String? blocked;
    if (successor != null) {
      blocked = 'This execution already has successor ${successor.id}.';
    } else if (isActive(e.state) ||
        service.manager.activeFor(e.projectId) != null) {
      blocked = 'An execution is still active for this project.';
    } else if (cont?.predecessor.id != e.id) {
      blocked = 'This is not the latest reviewed predecessor.';
    } else if (review['status'] != 'needs_correction') {
      blocked = 'This execution has no needs_correction review.';
    } else if (cont?.block != null) {
      blocked = cont!.block!.reason;
    }
    final proposed =
        blocked == null &&
        plan?['status'] == 'planned' &&
        plan?['follows_execution_id'] == e.id;
    return {
      'project': e.projectId,
      'execution_id': e.id,
      'state': proposed ? 'proposed' : 'blocked',
      'generation_started': false,
      'blocked_by': blocked != null
          ? 'continuation_gate'
          : proposed
          ? null
          : 'chatgpt_invocation_unavailable',
      'reason':
          blocked ??
          (proposed
              ? 'A complete proposal already exists; inspect it before approval.'
              : 'The Monitor cannot invoke a ChatGPT review task through the available MCP Events interface. Open the existing project Work chat and send the request below; no correction has been generated.'),
      'proposal': proposed ? plan : null,
      'review': review,
      'previous_assignment': ControlTools.currentPrompt(e),
      'project_constraints': {
        'instruction_files': p.instructionFiles,
        'branch': p.branch,
        'allowed_branches': p.allowedBranches,
        'agent': service.manager.agents.settings.read(p).agent,
        'model': service.manager.agents.settings.read(p).model,
        'effort': service.manager.agents.settings.read(p).effort,
      },
      'continuation': cont?.toJson(),
      if (blocked == null && !proposed)
        'chatgpt_request':
            'Use AI Bridge for project ${jsonEncode(e.projectId)} to prepare one complete correction of execution ${jsonEncode(e.id)}. '
            'Read its complete assignment with get_current_prompt, its recorded findings with get_review_evidence, get_error_report and get_test_evidence, '
            'and the applicable project instructions with get_project_context. Preserve the recorded review; do not re-review or invent findings. '
            'Publish the full correction with propose_next_assignment, follows_execution_id ${jsonEncode(e.id)}, continuation_kind correction, '
            'the same milestone identity, exact correction_reason and tests_to_rerun, objective and measurable acceptance_criteria. '
            'Preserve and declare its protected scope, owner-decision dependencies and exclusions. '
            'Show the complete proposal for owner approval when explicit project autonomy is absent. '
            'Launch only through the existing Bridge authorization gates; never grant protected approval or cancelled recovery yourself.',
    };
  }

  /// Pause / stop / resume from the dashboard. Always available (the
  /// user's own controls), with the same explicit-confirmation rules as
  /// the per-execution Stop: a custom header plus the project id repeated.
  Future<void> _retryEvent(
    HttpRequest req,
    String projectId,
    String eventId,
  ) async {
    Object? body;
    try {
      body = jsonDecode(await utf8.decoder.bind(req).join());
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    if (req.headers.value('x-bridge-monitor-action') != 'retry_event' ||
        body is! Map ||
        body['confirm'] != projectId ||
        body['subscription_id'] is! String) {
      return _json(req, 400, {
        'error': 'Requires project and subscription confirmation.',
      });
    }
    final outbox = service.mcpOutbox;
    final record = outbox?.read(eventId);
    final e = service.execution('${record?['execution_id']}');
    final latest = service.manager.recent(projectId, limit: 1);
    if (record == null ||
        e == null ||
        e.projectId != projectId ||
        latest.isEmpty ||
        latest.first.id != e.id ||
        service.manager.activeFor(projectId) != null ||
        service.manager
            .recent(projectId)
            .any((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x)) ||
        service.completions == null ||
        service.completions!.read(e)?['owner_report'] != null ||
        (record['kind'] != 'continuation' &&
            service.completions!.reviewOf(e)['status'] != 'not_reviewed')) {
      return _json(req, 409, {
        'error':
            'Event is missing, obsolete, reviewed or handled; nothing was resent.',
      });
    }
    try {
      outbox!.retry(eventId, body['subscription_id'] as String);
      return await _json(req, 200, {
        'event_id': eventId,
        'state': 'pending',
        'receipt': false,
      });
    } on StateError catch (e) {
      return _json(req, 409, {'error': e.message});
    }
  }

  Future<void> _automation(
    HttpRequest req,
    String projectId, {
    bool remote = false,
  }) async {
    final body = await utf8.decoder.bind(req).join();
    final Object? j;
    try {
      j = jsonDecode(body);
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    if (req.headers.value('x-bridge-monitor-action') != 'automation' ||
        j is! Map ||
        j['confirm'] != projectId) {
      return _json(req, 400, {'error': 'Requires explicit confirmation.'});
    }
    if (remote && !['pause', 'stop', 'resume'].contains(j['action'])) {
      return _json(req, 403, {
        'error': 'operation_unavailable_remotely',
        'reason':
            'Use the exact versioned approval action for assignment decisions.',
      });
    }
    final a = service.automation!;
    switch (j['action']) {
      case 'approve_proposal':
      case 'reject_proposal':
        if (!allowLaunch || launch == null) {
          return _json(req, 403, {
            'error': 'Starting tasks from the dashboard is disabled.',
          });
        }
        final id = j['proposal_id'];
        if (id is! String) {
          return _json(req, 400, {'error': 'proposal_id is required.'});
        }
        try {
          final plan = a.decideProposal(
            projectId,
            id,
            outcome: j['action'] == 'approve_proposal' ? 'approve' : 'reject',
            userRequest:
                'Confirmed ${j['action']} for exact proposal $id in the local Monitor.',
            caller: const {
              'channel': 'monitor',
              'authenticated': true,
              'access': 'local',
            },
          );
          if (j['action'] == 'reject_proposal') {
            return await _json(req, 200, {
              'proposal': plan,
              'launch_state': 'rejected',
            });
          }
          try {
            final out = await launch!(projectId, {'proposal_id': id});
            return await _json(req, 200, {...out, 'proposal_id': id});
          } on ToolError catch (e) {
            return await _json(req, 200, {
              'proposal': plan,
              'launch_state': 'blocked',
              'launch_blocked_because': e.message,
            });
          }
        } on ToolError catch (e) {
          return _json(req, 409, {'error': e.message});
        } on StateError catch (e) {
          return _json(req, 403, {'error': e.message});
        }
      case 'pause':
        return _json(
          req,
          200,
          a.pause(
            projectId,
            by: remote ? 'remote owner dashboard' : 'dashboard',
          ),
        );
      case 'stop':
        return _json(
          req,
          200,
          await a.stop(
            projectId,
            by: remote ? 'remote owner dashboard' : 'dashboard',
          ),
        );
      case 'resume':
        return _json(
          req,
          200,
          await a.resume(
            projectId,
            by: remote ? 'remote owner dashboard' : 'dashboard',
            userRequest:
                'Resume clicked and confirmed on the ${remote ? 'remote owner' : 'local'} dashboard.',
          ),
        );
    }
    return _json(req, 400, {'error': 'Unknown action.'});
  }

  /// Starts one task from the dashboard. It is `run_claude_task` with the
  /// same checks as ChatGPT's call (subscription, branch, automation gate,
  /// one task per worktree, successor and duplicate rules, owner-cancel
  /// recovery, protected-operation scope). Nothing here relaxes any of them:
  /// a refusal is returned as 409 with the Bridge's own reason.
  Future<void> _startTask(
    HttpRequest req,
    String projectId, {
    bool remote = false,
  }) async {
    final run = launch;
    if (!allowLaunch || run == null) {
      return _json(req, 403, {
        'error':
            'Starting tasks from the dashboard is disabled '
            '(monitor.allow_launch).',
      });
    }
    final body = await utf8.decoder.bind(req).join();
    final Object? j;
    try {
      j = jsonDecode(body);
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    if (req.headers.value('x-bridge-monitor-action') != 'launch' ||
        j is! Map ||
        j['confirm'] != projectId) {
      return _json(req, 400, {'error': 'Requires explicit confirmation.'});
    }
    final body2 = j;
    String? text(String key) {
      final v = body2[key];
      return v is String && v.trim().isNotEmpty ? v.trim() : null;
    }

    final assignment = text('assignment');
    final objective = text('objective');
    final criteria = text('acceptance_criteria');
    if (assignment == null ||
        objective == null ||
        criteria == null ||
        objective.length < 5 ||
        criteria.length < 5) {
      return _json(req, 400, {
        'error':
            'The assignment, its objective and measurable acceptance '
            'criteria are all required. No task was started.',
      });
    }
    final number = body2['milestone_number'];
    if (number != null && (number is! int || number < 0)) {
      return _json(req, 400, {
        'error': 'milestone_number must be a non-negative integer.',
      });
    }
    try {
      final project = service.manager.config.project(projectId)!;
      final relationship = text('follows_execution_id') == null
          ? 'new'
          : '${text('continuation_kind')}:${text('follows_execution_id')}';
      if (text('confirm_workspace') != project.path ||
          text('confirm_relationship') != relationship) {
        throw ToolError(
          'Confirm the selected project, exact worktree and task relationship before launching.',
        );
      }
      final targetProblem = assignmentTargetProblem(assignment, project);
      if (targetProblem != null) throw ToolError(targetProblem);
      final currentBranch = await service.manager
          .gitFor(project)
          .currentBranch();
      if ('${j['confirm_branch'] ?? ''}' != (currentBranch ?? '')) {
        throw ToolError(
          'The selected worktree branch changed since confirmation. Review the project target again.',
        );
      }
      var args = <String, Object?>{
        'assignment': assignment,
        '_confirmed_branch': currentBranch,
        'objective': objective,
        'acceptance_criteria': criteria,
        'agent': ?text('agent'),
        'model': ?text('model'),
        'effort': ?text('effort'),
        'milestone_number': ?number,
        'milestone_name': ?text('milestone_name'),
        'follows_execution_id': ?text('follows_execution_id'),
        'continuation_kind': ?text('continuation_kind'),
        'correction_reason': ?text('correction_reason'),
        // The dashboard shows the complete assignment for review before
        // this request can be sent.
        'shown_to_user': true,
      };
      // This authenticated owner confirmation authorizes exactly the displayed
      // assignment, using the same durable proposal path as ChatGPT.
      // It never changes autonomy or protected-operation authorizations.
      final automation = service.automation;
      final cont = automation?.continuation.evaluate(projectId);
      if (text('follows_execution_id') != null &&
          text('expected_review_at') != null &&
          (cont?.predecessor.id != text('follows_execution_id') ||
              cont?.review['at'] != text('expected_review_at'))) {
        throw ToolError(
          'The predecessor review changed since confirmation. Reopen Start Task to review its current state.',
        );
      }
      if (automation != null &&
          cont != null &&
          text('follows_execution_id') != null) {
        final branch = currentBranch;
        if (text('expected_review_at') != null &&
            automation.continuation.evaluate(projectId)?.review['at'] !=
                text('expected_review_at')) {
          throw ToolError(
            'The predecessor review changed since confirmation. Reopen Start Task to review its current state.',
          );
        }
        final resolvedForProposal = service.manager.agents.resolve(
          project,
          agentOverride: text('agent'),
          modelOverride: text('model'),
          effortOverride: text('effort'),
        );
        await service.manager.agents
            .adapterFor(resolvedForProposal.agent)
            .validateSelection(
              project,
              model: resolvedForProposal.model,
              effort: resolvedForProposal.effort,
            );
        final plan = automation.propose(
          projectId,
          assignment: assignment,
          objective: objective,
          acceptanceCriteria: criteria,
          autoStart: false,
          follows: text('follows_execution_id'),
          kind: text('continuation_kind'),
          correctionReason: text('correction_reason'),
          milestoneNumber: number as int?,
          milestoneName: text('milestone_name'),
          branch: branch,
          agent: text('agent'),
          model: text('model'),
          effort: text('effort'),
        );
        final id = plan['proposal_id'] as String;
        automation.decideProposal(
          projectId,
          id,
          outcome: 'approve',
          userRequest:
              'Confirmed the complete assignment, objective and acceptance criteria in the ${remote ? 'remote owner' : 'local'} Start Task dialog.',
          caller: {
            'channel': 'monitor',
            'authenticated': true,
            'access': remote ? 'remote' : 'local',
          },
        );
        args = {'proposal_id': id};
      }
      final out = await run(projectId, args);
      log('Dashboard started ${out['execution_id']} for $projectId.');
      await _json(req, 200, {
        'execution_id': out['execution_id'],
        'state': out['state'],
        'automation_state': service.automation?.stateOf(projectId),
      });
      return;
    } on ToolError catch (e) {
      await _json(req, 409, {'error': e.message});
      return;
    }
  }

  Future<void> _stop(
    HttpRequest req,
    Execution e, {
    bool remote = false,
  }) async {
    if (!allowStop) {
      return _json(req, 403, {
        'error':
            'Stopping from the dashboard is disabled (monitor.allow_stop).',
      });
    }
    final body = await utf8.decoder.bind(req).join();
    final Object? j;
    try {
      j = jsonDecode(body);
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    // Explicit confirmation: the body must repeat the execution id, and the
    // custom header cannot be sent by a cross-site form.
    if (req.headers.value('x-bridge-monitor-action') != 'stop' ||
        j is! Map ||
        j['confirm'] != e.id) {
      return _json(req, 400, {'error': 'Stop requires explicit confirmation.'});
    }
    if (j['project'] != null && j['project'] != e.projectId) {
      return _json(req, 409, {
        'error':
            'The confirmed execution belongs to another project. Nothing was cancelled.',
      });
    }
    final wasActive = isActive(e.state);
    final wasCancelling = e.cancelRequested;
    log('Dashboard stop requested for ${e.id}.');
    // Cancels exactly this execution; automation settings are untouched.
    final a = service.automation;
    try {
      final stopped = a != null
          ? await a.cancelExecution(
              e.id,
              by: remote
                  ? 'remote owner dashboard (Stop Execution)'
                  : 'dashboard (Stop Execution)',
              reason: 'Stop Execution confirmed on the dashboard.',
              projectId: e.projectId,
            )
          : await service.manager.stop(e.id);
      return await _json(req, 200, {
        'state': stopped.state.name,
        'outcome': !wasActive
            ? (stopped.state == ExecutionState.cancelled
                  ? 'already_cancelled'
                  : 'already_finished')
            : isActive(stopped.state)
            ? 'stopping'
            : wasCancelling
            ? 'already_cancelled'
            : 'cancelled',
        'execution_id': stopped.id,
        'project_id': stopped.projectId,
        'cancellation': stopped.cancellation,
        'automation_state': a?.stateOf(stopped.projectId),
      });
    } on ToolError catch (error) {
      return _json(req, 409, {
        'error': error.message,
        'execution_id': e.id,
        'project_id': e.projectId,
        'state': e.state.name,
      });
    }
  }

  /// Streams log events (with ids for Last-Event-ID resume) and periodic
  /// summaries. Reconnects resume after the last delivered sequence number,
  /// so nothing is shown twice.
  Future<void> _stream(HttpRequest req, Execution e) async {
    final t = service.tracker(e);
    final lastId = int.tryParse(
      req.headers.value('last-event-id') ??
          req.uri.queryParameters['after'] ??
          '',
    );
    final res = req.response
      ..statusCode = 200
      ..bufferOutput = false
      ..headers.set('Content-Type', 'text/event-stream; charset=utf-8')
      ..headers.set('Content-Encoding', 'identity')
      ..headers.set('X-Accel-Buffering', 'no');
    var open = true;
    var sent = lastId ?? -1;
    final generation = t.generation;
    void write(String frame) {
      if (!open) return;
      try {
        res.write(frame);
      } catch (_) {
        open = false;
      }
    }

    void sendEvent(MonitorEvent ev) {
      if (ev.seq <= sent) return; // Duplicate after reconnect or replay race.
      sent = ev.seq;
      write('id: ${ev.seq}\nevent: log\ndata: ${jsonEncode(ev.toJson())}\n\n');
    }

    var lastSummary = '';
    Future<void> pushSummary() async {
      if (t.generation != generation) {
        write('event: reset\ndata: {}\n\n');
        open = false;
        return;
      }
      final s = jsonEncode(await _summaryView(e));
      if (s != lastSummary) {
        lastSummary = s;
        write('event: summary\ndata: $s\n\n');
      }
    }

    final pending = <MonitorEvent>[];
    var replaying = true;
    Timer? summarySoon;
    final sub = t.events.listen((ev) {
      if (replaying) return pending.add(ev);
      sendEvent(ev);
      // New activity refreshes the counters promptly (debounced) instead of
      // waiting for the periodic tick.
      summarySoon ??= Timer(const Duration(milliseconds: 400), () {
        summarySoon = null;
        pushSummary();
      });
    });
    service.subscribe(t);
    // Lifecycle changes (finalizing, completed...) produce no stream events,
    // so push the summary as soon as the execution manager reports one.
    final lifecycle = service.manager.lifecycleChanges
        .where((id) => id == e.id)
        .listen((_) => pushSummary());

    write('retry: 2000\n\n');
    if (lastId == null) {
      final r = t.after(-1, limit: initialBacklog);
      if (r.gap && r.events.isNotEmpty) {
        write(
          'event: gap\ndata: ${jsonEncode({'before': r.events.first.seq})}\n\n',
        );
      }
      r.events.forEach(sendEvent);
    } else {
      final r = t.after(lastId, limit: 5000);
      if (r.gap) {
        write(
          'event: gap\ndata: ${jsonEncode({'after': lastId, 'before': r.events.firstOrNull?.seq})}\n\n',
        );
      }
      r.events.forEach(sendEvent);
    }
    replaying = false;
    pending.forEach(sendEvent);

    await pushSummary();
    // Pushed on change only: new log lines and lifecycle (above), and any other observed change (a review,
    // decision or delivery). A running execution's elapsed time also moves with the heartbeat; a finished one's
    // summary is the shared view, so an open page costs nothing while nothing changes.
    final changes = _changes.stream.listen((_) {
      summarySoon ??= Timer(const Duration(milliseconds: 400), () {
        summarySoon = null;
        pushSummary();
      });
    });
    final beat = Timer.periodic(_heartbeat, (_) {
      write(': ping\n\n');
      if (isActive(e.state)) pushSummary();
    });
    final closed = Completer<void>();
    unawaited(
      res.done.then((_) {}, onError: (_) {}).whenComplete(() {
        if (!closed.isCompleted) closed.complete();
      }),
    );
    while (open && !closed.isCompleted) {
      await Future.any([
        closed.future,
        Future<void>.delayed(const Duration(seconds: 1)),
      ]);
    }
    summarySoon?.cancel();
    beat.cancel();
    await changes.cancel();
    await sub.cancel();
    await lifecycle.cancel();
    service.unsubscribe(t);
    try {
      await res.close();
    } catch (_) {}
  }

  /// Bridge-wide live updates: the execution overview whenever an
  /// execution is created or changes lifecycle, and sanitized MCP activity.
  /// An execution's summary: built once per revision when it has finished
  /// (nothing about it moves without a change event), always fresh while it
  /// runs (its elapsed time moves); the server's health is read fresh.
  Future<Map<String, Object?>> _summaryView(Execution e) async {
    if (isActive(e.state)) return service.summary(e);
    final t = service.tracker(e);
    final s = await views.get(
      'summary|${e.id}|${e.lifecycle}|${t.generation}|${t.lastSeq}',
      () => service.summary(e),
    );
    return {...s, 'bridge': service.liveOverview()['bridge']};
  }

  /// The overview for this audience: its state part built once per revision
  /// and shared, with the cheap live part (health, the handoff agent's
  /// heartbeat) read fresh.
  Map<String, Object?> _overviewView(bool readOnly, {String? role}) => {
    ...views.sync(
      'overview|$readOnly|$role',
      () => _overview(readOnly, role: role),
    ),
    ...service.liveOverview(),
  };

  Map<String, Object?> _overview(bool readOnly, {String? role}) => {
    'owner_actions': {
      'signature': approvals.ownerActions.signature(),
      'pending_proposals': approvals.ownerActions.pendingProposals,
    },
    ...service.overview(),
    'allow_stop': allowStop && role == 'owner',
    'allow_launch': allowLaunch && launch != null && role == 'owner',
    'read_only': readOnly,
    // Remote access keeps its transport identity; individual capabilities
    // distinguish the owner's supported actions from viewer-only access.
    'approval_actions': role == 'owner' && service.approvals != null,
    'authentication': {
      'state': role == 'owner'
          ? 'authenticated_owner'
          : role == 'viewer'
          ? 'authenticated_viewer'
          : 'signed_out',
      'role': role,
      'remote': readOnly,
    },
    'capabilities': {
      'task_creation': role == 'owner' && allowLaunch && launch != null,
      'automation_controls': role == 'owner' && service.automation != null,
      'execution_stop': role == 'owner' && allowStop,
      'proposal_scope_authorization':
          role == 'owner' &&
          (!readOnly || !service.manager.config.resumeRequiresLocal),
      'owner_decisions': role == 'owner' && service.approvals != null,
      'proposal_approvals':
          role == 'owner' &&
          service.approvals != null &&
          allowLaunch &&
          launch != null,
    },
  };

  Future<void> _bridgeEvents(
    HttpRequest req,
    bool readOnly, {
    String? Function()? remoteRole,
  }) async {
    final res = req.response
      ..statusCode = 200
      ..bufferOutput = false
      ..headers.set('Content-Type', 'text/event-stream; charset=utf-8')
      ..headers.set('Content-Encoding', 'identity');
    var open = true;
    void write(String frame) {
      if (!open) return;
      try {
        res.write(frame);
      } catch (_) {
        open = false;
      }
    }

    _watchChanges();
    var last = '';
    void overview() {
      if (readOnly && remoteRole?.call() == null) {
        write('event: session_expired\ndata: {}\n\n');
        open = false;
        unawaited(res.close());
        return;
      }
      final body = _overviewView(
        readOnly,
        role: readOnly ? remoteRole?.call() : 'owner',
      );
      final s = jsonEncode(body);
      if (s == last) return;
      last = s;
      write('event: overview\ndata: ${jsonEncode(_stamped(body))}\n\n');
    }

    Timer? soon;
    void overviewSoon() =>
        soon ??= Timer(const Duration(milliseconds: 250), () {
          soon = null;
          overview();
        });
    write('retry: 2000\n\n');
    overview();
    final subs = [
      // Every observed change, including state written by other processes.
      _changes.stream.listen((_) => overviewSoon()),
      service.manager.lifecycleChanges.listen((_) => overviewSoon()),
      service.manager.agents.settings.changes.listen((_) => overviewSoon()),
      if (service.activity != null)
        service.activity!.updates.listen((entry) {
          write('event: mcp\ndata: ${jsonEncode(entry)}\n\n');
          overviewSoon();
        }),
      if (service.automation != null)
        service.automation!.changes.listen((_) => overviewSoon()),
      if (service.approvals != null)
        service.approvals!.changes.listen((_) => overviewSoon()),
      if (service.approvals != null)
        service.approvals!.decisions.changes.listen((_) => overviewSoon()),
      if (service.reconciler != null)
        service.reconciler!.changes.listen((_) => overviewSoon()),
      if (service.mcpOutbox != null)
        service.mcpOutbox!.changes.listen((_) => overviewSoon()),
      if (service.events != null)
        service.events!.changes.listen((id) {
          if (!id.startsWith('evt-exec_')) return;
          write(
            'event: completion\ndata: ${jsonEncode({'execution_id': id.substring(4)})}\n\n',
          );
        }),
      if (service.completions != null)
        service.completions!.updates.listen((r) {
          write(
            'event: completion\ndata: ${jsonEncode({'execution_id': r['execution_id'], 'project_id': r['project_id'], 'final_state': r['final_state'], 'review': r['review'], 'notification': r['notification']})}\n\n',
          );
          overviewSoon();
        }),
    ];
    // A named event, not only a comment: script can see it, so a client can tell a quiet healthy stream from a
    // half-open one and re-establish the connection (one connection attempt is bounded; the workflow is never ended).
    // The heartbeat also carries a change to the live part of the overview (health, the handoff agent); the state
    // part is reused from the shared view, so a quiet Bridge rebuilds nothing.
    final beat = Timer.periodic(_heartbeat, (_) {
      write(': ping\n\nevent: heartbeat\ndata: ${jsonEncode({'generated_at': DateTime.now().toUtc().toIso8601String(), 'boot_id': _bootId, 'revision': _revision, 'interval_seconds': _heartbeat.inSeconds})}\n\n');
      overview();
    });
    await res.done.then((_) {}, onError: (_) {});
    open = false;
    soon?.cancel();
    beat.cancel();
    for (final s in subs) {
      await s.cancel();
    }
  }

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', 'application/json; charset=utf-8')
      ..headers.set('X-Bridge-Generated-At', DateTime.now().toUtc().toIso8601String())
      ..headers.set('X-Bridge-Boot-Id', _bootId)
      ..headers.set('X-Bridge-Revision', '$_revision')
      ..add(utf8.encode(jsonEncode(body)));
    await req.response.close();
  }

  static Map<String, Object?>? _jsonFile(String path) {
    final f = File(path);
    if (!f.existsSync()) return null;
    try {
      return (jsonDecode(f.readAsStringSync()) as Map).cast<String, Object?>();
    } catch (_) {
      return null;
    }
  }

  static Future<void> _notFound(HttpRequest req) =>
      _json(req, 404, {'error': 'not_found'});
}
