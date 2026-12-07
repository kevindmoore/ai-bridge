import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../execution/execution.dart';
import '../log.dart';
import '../mcp/mcp_event_outbox.dart';
import '../mcp/mcp_events.dart';
import '../state_file.dart';
import '../state_lock.dart';
import 'automation.dart';
import 'bridge_constants.dart';
import 'owner_decisions.dart';

/// Durable transition events: `owner.decision_recorded` and `work.started`.
///
/// A stopping point (`StoppingPoints`) is a condition that holds while something waits. These two are different:
/// each is a one-time fact that is durably recorded and stays true, so each is derived from the permanent record
/// itself and published once:
///
/// * an owner decision recorded in the decision store (every history entry that carries an owner action or the
///   owner's words: choose, approve, reject, defer, from the Monitor, `submit_owner_decision` or the CLI) and an
///   exact assignment-proposal approval or rejection (`planned.approval` and `proposal_history`);
/// * a Claude Code execution whose process was actually spawned (`startedAt` set). A queued, held or merely
///   authorized assignment has no `startedAt` and publishes nothing.
///
/// Identity. The key names the fact (decision id plus the recorded action's time and outcome; proposal id plus
/// state and time; execution id). The ledger (`state/transition_events/<project>.json`) assigns the event id and
/// stores the immutable body before the outbox is offered; an entry is marked offered only after the outbox accepted
/// it. A scan repeats nothing that is marked offered (so a restart, a retry or a refresh never sends it twice) and
/// re-offers an entry that was committed but not yet offered (so a crash between the two loses nothing).
///
/// No backlog. The first scan of a project records a `baseline_at`; facts recorded before it are history, not
/// events. A subscription created later never receives an earlier transition: unlike a stopping point, a
/// transition is not a condition that is still current.
///
/// The body states only what the Bridge committed. It never claims that ChatGPT received, displayed or pushed the
/// message: the Bridge can observe a webhook answer (a 2xx proves only that the endpoint accepted the request).
class TransitionEvents {
  TransitionEvents({required this.automation, required this.outbox, this.center, this.debounce = const Duration(milliseconds: 250)});

  final AutomationControl automation;
  final McpEventOutbox outbox;
  final OwnerDecisionCenter? center;
  final Duration debounce;

  final _timers = <String, Timer>{};
  final _chains = <String, Future<void>>{};
  final _subs = <StreamSubscription<Object?>>[];
  bool _disposed = false;

  String get _stateDir => automation.manager.config.stateDir;
  String _ledgerPath(String projectId) => '$_stateDir/transition_events/$projectId.json';

  static const publicationNote =
      'The Bridge committed this change to durable state before publishing it. A 2xx answer from the subscription callback proves only that the webhook endpoint accepted the request; the Bridge cannot observe whether ChatGPT ran the automation, posted a message in the target conversation, or whether it was displayed or pushed.';

  // ------------------------------------------------------------------ derive

  /// Every transition fact in the persisted state of [projectId] (all history, no baseline applied). Pure.
  List<Map<String, Object?>> facts(String projectId) {
    final project = automation.manager.config.project(projectId);
    if (project == null) return const [];
    final out = <Map<String, Object?>>[
      ..._decisionFacts(projectId),
      ..._proposalFacts(projectId),
      ..._startFacts(projectId),
    ];
    out.sort((a, b) {
      final c = '${a['at']}'.compareTo('${b['at']}');
      return c != 0 ? c : '${a['key']}'.compareTo('${b['key']}');
    });
    return out;
  }

  List<Map<String, Object?>> _decisionFacts(String projectId) {
    final c = center;
    if (c == null) return const [];
    final out = <Map<String, Object?>>[];
    for (final d in c.decisions.stored(projectId)) {
      final history = (d['history'] as List? ?? const []).whereType<Map>();
      for (final h in history) {
        final action = (h['owner_action'] as Map?)?.cast<String, Object?>();
        if (action == null && h['user_request'] == null) continue;
        final at = '${h['at'] ?? ''}';
        if (at.isEmpty) continue;
        final outcome = '${action?['outcome'] ?? 'resolved'}';
        final identity = (action?['identity'] as Map?)?.cast<String, Object?>();
        out.add({
          'name': ownerDecisionRecorded,
          'kind': 'decision_recorded',
          'key': 'decision:${d['id']}:$outcome:$at',
          'at': at,
          'project_id': projectId,
          'execution_id': d['execution_id'],
          'decision': {
            'id': d['id'],
            'version': action?['decision_version'],
            'kind': d['kind'],
            'category': d['category'],
            'operation': d['operation'],
            // The stored history state is the lifecycle state at the click; an approval that carries a decision-scoped
            // authorization has resulted in `authorized_by_owner` (what a fresh decision read reports). Derived from
            // this recorded transition alone, so a retry or restart yields the identical payload.
            'state_after': outcome == 'approve' && h['authorization'] != null ? 'authorized_by_owner' : h['state'],
          },
          'choice': {
            'outcome': outcome,
            'option': action?['option'],
            'option_label': action?['option_label'],
            'text': h['decision'],
          },
          'recorded_by': {
            'source': action?['source'] ?? (h['by'] == null ? null : 'cli_or_tool'),
            'identity': identity,
            'by': h['by'],
            'request_id': action?['request_id'],
          },
          'authorization': h['authorization'],
          'owner_words': h['user_request'],
        });
      }
    }
    return out;
  }

  List<Map<String, Object?>> _proposalFacts(String projectId) {
    final s = automation.read(projectId);
    final out = <Map<String, Object?>>[];
    for (final p in [...((s['proposal_history'] as List?) ?? const []), s['planned']].whereType<Map>()) {
      final a = (p['approval'] as Map?)?.cast<String, Object?>();
      final state = '${a?['state']}';
      if (a == null || (state != 'approved' && state != 'rejected')) continue;
      final at = '${a['at'] ?? ''}';
      final id = '${p['proposal_id']}';
      if (at.isEmpty || id.isEmpty || id == 'null') continue;
      out.add({
        'name': ownerDecisionRecorded,
        'kind': 'decision_recorded',
        'key': 'proposal:$id:$state:$at',
        'at': at,
        'project_id': projectId,
        'execution_id': p['follows_execution_id'],
        'proposal': {
          'id': id,
          // The version the owner acted on: the Monitor's proposal version when it sent one, else the plan's exact sha256.
          'version': a['request_version'] ?? p['sha256'],
          'objective': p['objective'],
          'follows_execution_id': p['follows_execution_id'],
          'plan_sha256': p['sha256'],
          'planned_execution_id': p['execution_id'],
        },
        'choice': {'outcome': state == 'approved' ? 'approve' : 'reject', 'option': null, 'option_label': null, 'text': null},
        'recorded_by': {'source': a['origin'] is Map ? (a['origin'] as Map)['channel'] : null, 'identity': a['origin'], 'by': null, 'request_id': null},
        'owner_words': a['user_request'],
        'decision_state_after': state,
      });
    }
    return out;
  }

  List<Map<String, Object?>> _startFacts(String projectId) {
    final out = <Map<String, Object?>>[];
    for (final e in automation.manager.recent(projectId, limit: 50)) {
      final at = e.startedAt;
      if (at == null || e.state == ExecutionState.queued) continue;
      final proposal = (e.continuation?['proposal'] as Map?)?.cast<String, Object?>();
      out.add({
        'name': workStarted,
        'kind': 'work_started',
        'key': 'start:${e.id}',
        'at': at.toUtc().toIso8601String(),
        'project_id': projectId,
        'execution_id': e.id,
        'proposal_id': proposal?['id'],
        'follows_execution_id': e.followsExecutionId,
        'objective': e.objective,
        'launch_authority': e.launchAuthority,
        'continuation_kind': e.continuation?['kind'],
      });
    }
    return out;
  }

  // -------------------------------------------------------------------- body

  static String sha8(Object? v) => sha256.convert(utf8.encode('$v')).toString().substring(0, 8);

  /// The facts at publication, never rewritten afterwards. State changes after the commit are other events.
  Map<String, Object?> _body(Map<String, Object?> f, String id, int sequence, String committedAt) {
    final started = f['name'] == workStarted;
    final data = <String, Object?>{
      'event_id': id,
      'project_id': f['project_id'],
      'kind': f['kind'],
      'occurrence': 1,
      'sequence': sequence,
      'state_version': sha8(canonicalJson({...f, 'at': null})) + sha8(id),
      'committed_at': committedAt,
      'occurred_at': f['at'],
      'execution_id': f['execution_id'],
      ...(started ? _startedData(f) : _decisionData(f)),
      'delivery': {
        'bridge_publication': 'The Bridge committed this event before publishing it; it is delivered to each active subscription as a signed webhook.',
        'chatgpt_receipt': 'not_observable',
        'note': publicationNote,
      },
      'instructions': started
          ? 'Say "Task started" with the exact execution_id, proposal/predecessor ids, objective and running state from this payload. Verify fresh read-only project state first. Do not start a new review, request an owner decision or create a successor because of this event. A repeat of this event_id is already handled. The Bridge cannot confirm the message is displayed or pushed.'
          : 'Say "Decision recorded" with the exact decision or proposal id, version, choice, actor and resulting state from this payload; an approval only authorizes work and is not proof that work started (that is work.started). Verify fresh read-only project state first. Do not start a new review, decide anything for the owner, or create a successor because of this event. A repeat of this event_id is already handled. The Bridge cannot confirm the message is displayed or pushed.',
    };
    return {'eventId': id, 'name': f['name'], 'timestamp': committedAt, 'data': data, 'cursor': null};
  }

  Map<String, Object?> _startedData(Map<String, Object?> f) {
    final e = automation.manager.get('${f['execution_id']}');
    final proposalId = f['proposal_id'];
    final approval = proposalId == null ? null : _proposalApproval('${f['project_id']}', '$proposalId');
    final authority = '${f['launch_authority']}';
    final agentName = agentDisplayName(e?.agent ?? f['agent'] as String?);
    return {
      'what': '$agentName execution ${f['execution_id']} has started.',
      'objective': f['objective'],
      'started_at': f['at'],
      'proposal_id': proposalId,
      'predecessor_execution_id': f['follows_execution_id'],
      'continuation_kind': f['continuation_kind'],
      'authority': {
        'launch_authority': authority,
        'basis': switch (authority) {
          'autonomous' => 'the persistent routine-development authorization (autonomous successor of an accepted predecessor)',
          'autonomous_correction' => 'the persistent routine-development authorization (correction of a predecessor reviewed as needing correction)',
          'batch' => 'an owner-approved batch',
          _ => proposalId != null ? 'an exact owner-approved proposal' : 'a manual launch',
        },
        'proposal_approval': ?approval,
      },
      'running': {'running': e != null && isActive(e.state), 'state': e?.lifecycle, 'execution_id': f['execution_id'], 'observed_at': DateTime.now().toUtc().toIso8601String()},
      'next_action': {'who': e?.agent ?? f['agent'] ?? 'agent', 'action': 'The execution runs; ChatGPT reviews it when execution.completed is published.'},
    };
  }

  Map<String, Object?>? _proposalApproval(String projectId, String id) {
    final s = automation.read(projectId);
    for (final p in [s['planned'], ...((s['proposal_history'] as List?) ?? const [])].whereType<Map>()) {
      if (p['proposal_id'] != id) continue;
      final a = p['approval'] as Map?;
      if (a == null) continue;
      return {'state': a['state'], 'at': a['at'], 'origin': a['origin'], 'request_version': a['request_version']};
    }
    return null;
  }

  Map<String, Object?> _decisionData(Map<String, Object?> f) {
    final projectId = '${f['project_id']}';
    final choice = f['choice'] as Map;
    final outcome = '${choice['outcome']}';
    final isProposal = f['proposal'] != null;
    final proposal = (f['proposal'] as Map?)?.cast<String, Object?>();
    final plannedExecution = proposal?['planned_execution_id'];
    final launched = plannedExecution == null ? null : automation.manager.get('$plannedExecution');
    final started = launched?.startedAt != null && launched!.state != ExecutionState.queued;
    final stateAfter = isProposal ? '${f['decision_state_after']}' : '${(f['decision'] as Map)['state_after']}';
    final authorizesWork = isProposal ? outcome == 'approve' : f['authorization'] != null;
    final who = switch ((isProposal, outcome)) {
      (true, 'approve') => 'bridge (launches the approved assignment once if every gate permits; watch work.started)',
      (true, _) => 'chatgpt (proposes a different assignment; nothing starts)',
      (false, 'defer') => 'owner (the decision is still unresolved)',
      (false, 'approve') when authorizesWork =>
        'chatgpt (the reviewer saves a correction proposal if none exists; the authorization approves no assignment and nothing starts until a proposal passes its own approval and every gate)',
      _ => 'bridge (re-evaluates continuation; any authorized successor starts once and publishes work.started)',
    };
    return {
      'label': 'Decision recorded',
      'what': isProposal
          ? 'The owner ${outcome == 'approve' ? 'approved' : 'rejected'} the exact assignment proposal ${proposal!['id']}.'
          : 'The owner recorded "$outcome" on decision ${(f['decision'] as Map)['id']}.',
      if (f['decision'] != null) 'decision': f['decision'],
      if (f['proposal'] != null) 'proposal': f['proposal'],
      'choice': f['choice'],
      'recorded_by': f['recorded_by'],
      'recorded_at': f['at'],
      'owner_words': f['owner_words'],
      'resulting_state': stateAfter,
      'work': {
        'authorized': authorizesWork,
        'authorization_id': f['authorization'],
        'execution_id': plannedExecution,
        'execution_queued': launched != null && launched.state == ExecutionState.queued,
        'execution_started': started,
        'note': 'An approval or authorization is not proof that work started. work.started is published only when an execution actually runs. Facts here are as of publication.',
      },
      'next_action': {'who': who, 'action': outcome == 'defer' ? 'The owner decides later.' : 'No owner action is needed for this recorded decision.'},
      'running': {
        'running': automation.manager.activeFor(projectId)?.state == ExecutionState.running,
        'execution_id': automation.manager.activeFor(projectId)?.id,
        'state': automation.manager.activeFor(projectId)?.lifecycle,
      },
    };
  }

  // ------------------------------------------------------------------ ledger

  Map<String, Object?> _readLedger(String projectId) {
    final r = readStateJson(_ledgerPath(projectId), supportedVersion: 1);
    if (r.missing) return {'schema_version': 1, 'sequence': 0, 'entries': <String, Object?>{}};
    if (r.fault != null) throw r.fault!;
    return r.map!;
  }

  /// Commits new facts to the ledger and offers every entry that was committed but not yet offered. Serialized per
  /// project, idempotent, safe from any trigger.
  Future<List<String>> reconcile(String projectId) {
    final prior = _chains[projectId] ?? Future<void>.value();
    final run = prior.catchError((Object _) {}).then((_) => _reconcile(projectId));
    _chains[projectId] = run.then<void>((_) {}, onError: (Object _) {});
    return run;
  }

  Future<List<String>> _reconcile(String projectId) async {
    if (_disposed) return const [];
    final current = facts(projectId);
    final now = DateTime.now().toUtc().toIso8601String();
    final due = <Map<String, Object?>>[];
    try {
      StateLock.run('${_ledgerPath(projectId)}.lock', () {
        final ledger = _readLedger(projectId);
        final entries = (ledger['entries'] as Map).cast<String, Object?>();
        var sequence = (ledger['sequence'] as int?) ?? 0;
        final firstScan = ledger['baseline_at'] == null;
        final baseline = '${ledger['baseline_at'] ?? now}';
        var changed = firstScan;
        for (final f in current) {
          final key = '${f['key']}';
          if (entries.containsKey(key)) continue;
          // History before the first scan is not an event (never replay a backlog).
          if ('${f['at']}'.compareTo(baseline) < 0) continue;
          sequence += 1;
          final id = 'evt-sp-${f['kind']}-${sha8(key)}${sha8('$projectId$key').substring(0, 4)}-o1';
          entries[key] = {'id': id, 'sequence': sequence, 'committed_at': now, 'body': _body(f, id, sequence, now)};
          changed = true;
          log('Transition event for $projectId: ${f['kind']} ($id).');
        }
        for (final en in entries.values.whereType<Map>()) {
          if (en['offered_at'] == null) due.add(en.cast<String, Object?>());
        }
        if (changed) {
          writeAtomic(_ledgerPath(projectId), const JsonEncoder.withIndent(' ').convert({'schema_version': 1, 'baseline_at': baseline, 'sequence': sequence, 'entries': entries}));
        }
      });
    } on Object catch (e) {
      log('Transition events for $projectId could not be committed: $e');
      return const [];
    }
    due.sort((a, b) => (a['sequence'] as int).compareTo(b['sequence'] as int));
    final offered = <String>[];
    for (final en in due) {
      try {
        await outbox.enqueuePoint((en['body'] as Map).cast<String, Object?>());
        _markOffered(projectId, '${en['id']}');
        offered.add('${en['id']}');
      } on Object catch (e) {
        log('Transition event ${en['id']} could not be queued yet: $e');
        break; // keep order: a later event is not offered before an earlier one
      }
    }
    return offered;
  }

  void _markOffered(String projectId, String id) => StateLock.run('${_ledgerPath(projectId)}.lock', () {
    final ledger = _readLedger(projectId);
    final entries = (ledger['entries'] as Map).cast<String, Object?>();
    for (final en in entries.values.whereType<Map>()) {
      if (en['id'] == id && en['offered_at'] == null) en['offered_at'] = DateTime.now().toUtc().toIso8601String();
    }
    writeAtomic(_ledgerPath(projectId), const JsonEncoder.withIndent(' ').convert({...ledger, 'entries': entries}));
  });

  Future<void> reconcileAll() async {
    for (final p in automation.manager.config.activeProjects) {
      await reconcile(p.id);
    }
  }

  // ----------------------------------------------------------------- status

  /// The newest events with the delivery stages the Bridge can observe, for the Monitor. Never states receipt.
  List<Map<String, Object?>> summaries(String projectId, {int limit = 10}) {
    final r = readStateJson(_ledgerPath(projectId), supportedVersion: 1);
    final entries = ((r.map?['entries'] as Map?) ?? const {}).values.whereType<Map>().toList()
      ..sort((a, b) => (b['sequence'] as int).compareTo(a['sequence'] as int));
    return [
      for (final en in entries.take(limit))
        _summary(en.cast<String, Object?>()),
    ];
  }

  Map<String, Object?> _summary(Map<String, Object?> en) {
    final body = (en['body'] as Map).cast<String, Object?>();
    final data = (body['data'] as Map).cast<String, Object?>();
    final record = outbox.read('${en['id']}');
    final deliveries = ((record?['deliveries'] as Map?) ?? const {}).values.whereType<Map>().toList();
    int count(String s) => deliveries.where((d) => d['state'] == s).length;
    return {
      'event_id': en['id'],
      'name': body['name'],
      'sequence': en['sequence'],
      'committed_at': en['committed_at'],
      'execution_id': data['execution_id'],
      'stages': {
        'committed': true,
        'offered_to_outbox': en['offered_at'] != null,
        'subscriptions': deliveries.length,
        'webhook_accepted': count('delivered'),
        'webhook_pending_or_retrying': count('pending'),
        'webhook_failed': count('failed'),
        'not_sent': count('not_sent'),
        'chatgpt_receipt': 'not_observable',
        'message_displayed_or_pushed': 'unknown',
      },
    };
  }

  // ------------------------------------------------------------------ listen

  /// Every committed-change signal only schedules a scan of persisted state.
  void listen() {
    void on(Stream<Object?>? s, String? Function(Object? v) project) {
      if (s == null) return;
      _subs.add(s.listen((v) {
        final id = project(v);
        if (id == null) {
          for (final p in automation.manager.config.activeProjects) {
            _schedule(p.id);
          }
        } else {
          _schedule(id);
        }
      }));
    }

    on(automation.manager.lifecycleChanges, (v) => v is Execution ? v.projectId : null);
    on(automation.changes, (v) => '$v');
    on(center?.decisions.changes, (v) => '$v');
    on(center?.changes, (_) => null);
  }

  void _schedule(String projectId) {
    if (_disposed) return;
    _timers[projectId]?.cancel();
    _timers[projectId] = Timer(debounce, () => unawaited(reconcile(projectId)));
  }

  void dispose() {
    _disposed = true;
    for (final t in _timers.values) {
      t.cancel();
    }
    for (final s in _subs) {
      unawaited(s.cancel());
    }
  }
}
