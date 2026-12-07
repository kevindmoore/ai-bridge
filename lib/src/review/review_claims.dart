import '../state_file.dart';
import 'dart:convert';
import 'dart:io';

import '../state_lock.dart';

/// A review decision presented with a superseded claim token.
class StaleReviewToken implements Exception {
  StaleReviewToken(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The outcome of a claim attempt. [token] is the claim's generation (a
/// fencing token) when [granted].
class ClaimResult {
  ClaimResult({
    required this.granted,
    required this.claim,
    this.reason,
    this.tookOver = false,
  });
  final bool granted;
  final Map<String, Object?> claim;
  final String? reason;
  final bool tookOver;
  int? get token => granted ? claim['generation'] as int? : null;
}

/// Who is reviewing a finished execution: the local path (the Chrome
/// handoff and the conversation it reaches) or ChatGPT's scheduled task.
///
/// Ownership is durable and fenced, never leased:
/// - a claim has no expiry; it ends when a review is recorded, when its
///   holder gives it up (a local delivery that was not submitted), or by a
///   takeover;
/// - every change of holder increases the **generation**, the fencing
///   token: a decision presented with an older generation is rejected, so
///   a reviewer that was taken over (or a resumed, interrupted run) can
///   never overwrite a later decision;
/// - a takeover is allowed only after the claimant has seen the holder make
///   **no review progress** (no evidence fetched, no renewal) between two
///   of its own checks. That never assumes the holder stopped; it is safe
///   because the old holder is fenced out.
/// - A claim is coordination only: only a recorded review counts.
///
/// One file per execution under `<state>/chatgpt_handoff/claims/`, shared
/// by the bridge server (MCP) and the handoff agent (separate processes);
/// every change runs under an OS file lock released by the kernel if a
/// process dies.
class ReviewClaims {
  ReviewClaims(
    this.stateDir, {
    DateTime Function()? clock,
    bool Function(int pid)? isAlive,
  }) : _clock = clock ?? (() => DateTime.now().toUtc()),
       _alive = isAlive ?? _processAlive;

  final String stateDir;
  final DateTime Function() _clock;
  final bool Function(int pid) _alive;

  static bool _processAlive(int p) {
    if (p <= 0) return false;
    final r = Process.runSync('ps', ['-o', 'stat=', '-p', '$p']);
    final s = '${r.stdout}'.trim();
    return r.exitCode == 0 && s.isNotEmpty && !s.startsWith('Z');
  }

  /// Holders: the handoff agent's delivery (and the conversation answering
  /// it), a ChatGPT conversation reviewing on its own, the scheduled task.
  static const local = 'local_handoff';
  static const chat = 'conversation';
  static const cloud = 'scheduled_task';

  /// A ChatGPT task triggered by a completion event (the MCP event
  /// `execution.completed`, or the GitHub pull request). It runs once per
  /// event, so a claim it holds without progress since the grant is taken
  /// over by the next path that checks (it will not come back).
  static const eventTask = 'event_task';

  /// Observers (who checks): the handoff agent, a conversation, the
  /// scheduled task.
  static const localAgent = 'local_agent';
  static const conversation = 'conversation';
  static const scheduledTask = 'scheduled_task';

  String get _dir => '$stateDir/chatgpt_handoff/claims';
  String _path(String exec) => '$_dir/$exec.json';

  DateTime get now => _clock();

  Map<String, Object?> read(String exec) {
    final r = readStateJson(_path(exec));
    if (r.missing) return {};
    // A damaged claim is not a free claim at generation 0: that would reset the fencing token and let a second
    // reviewer in. Readers get a fault marker; `_write` refuses to replace the damaged file.
    return r.fault != null ? faultMarker(r.fault!) : r.map!;
  }

  /// Every execution's claim record.
  List<Map<String, Object?>> all() {
    final d = Directory(_dir);
    if (!d.existsSync()) return [];
    return [
      for (final f in d.listSync().whereType<File>())
        if (f.path.endsWith('.json'))
          read(f.uri.pathSegments.last.replaceAll('.json', '')),
    ];
  }

  /// The claim on [exec] while someone holds it (no review recorded yet).
  Map<String, Object?>? active(String exec) {
    final c = read(exec);
    return c['state'] == 'claimed' ? c : null;
  }

  /// What the bridge has recorded of review work on [exec]: evidence
  /// requests, completion-event fetches, claim renewals. Identity only (no
  /// clock arithmetic): any change means the holder made progress.
  String activity(String exec, [Map<String, Object?>? claim]) {
    Map<String, Object?> j(String p) {
      try {
        return (jsonDecode(File(p).readAsStringSync()) as Map)
            .cast<String, Object?>();
      } catch (_) {
        return const {};
      }
    }

    final q =
        (j('$stateDir/executions/$exec/completion.json')['review_requests']
            as Map?) ??
        const {};
    final ev = j('$stateDir/completion_events/evt-$exec.json');
    final c = claim ?? read(exec);
    return '${q['count']}|${q['last_at']}|${ev['last_fetch_at']}|'
        '${c['generation']}|${c['renewed_at']}';
  }

  /// Whether the completion of [exec] went, or is going, to an MCP Events
  /// subscription: its event-triggered task is then the preferred
  /// reviewer. True for a delivery that is pending or delivered, or, before
  /// the outbox recorded one, an active verified subscription for
  /// [projectId]. A failed or unsent delivery leaves the other paths.
  bool eventPathExpected(String exec, String projectId) {
    Map<String, Object?> j(String p) {
      try {
        return (jsonDecode(File(p).readAsStringSync()) as Map)
            .cast<String, Object?>();
      } catch (_) {
        return const {};
      }
    }

    final delivery = j('$stateDir/mcp_events/deliveries/evt-$exec.json');
    final states = [
      for (final v in ((delivery['deliveries'] as Map?) ?? const {}).values)
        (v as Map)['state'],
    ];
    if (delivery.isNotEmpty) {
      return states.any((s) => s == 'pending' || s == 'delivered');
    }
    final at = now;
    return [
      for (final s
          in (j('$stateDir/mcp_events/subscriptions.json')['subscriptions']
                  as List?) ??
              const [])
        if (s is Map &&
            s['state'] == 'active' &&
            s['verified_at'] != null &&
            (s['arguments'] as Map?)?['project_id'] == projectId &&
            (s['expires_at'] == null ||
                DateTime.parse('${s['expires_at']}').isAfter(at)))
          s,
    ].isNotEmpty;
  }

  /// Whether [observer] (a conversation, the scheduled task or the handoff
  /// agent) leaves the still unclaimed review of [exec] to the
  /// event-triggered task the completion went to. A status check then
  /// reserves nothing. It stops deferring once it has seen no review
  /// progress between two of its own checks ([spacing] apart, for the
  /// agent's frequent checks): that is never an expiry, and the task, if it
  /// comes later, finds the review claimed (fenced) and waits. False when
  /// the review is claimed or recorded (the claim rules apply).
  bool deferToEventTask(
    String exec,
    String observer, {
    Duration spacing = Duration.zero,
  }) => StateLock.run('$_dir/$exec.lock', () {
    final c = read(exec);
    if (c['state'] == 'claimed' || c['state'] == 'reviewed') return false;
    final mark = activity(exec, c);
    final at = now;
    final seen = ((c['deferred'] as Map?) ?? const {}).cast<String, Object?>();
    final mine = (seen[observer] as Map?)?.cast<String, Object?>();
    if (mine != null &&
        mine['mark'] == mark &&
        at.difference(DateTime.parse('${mine['at']}')) >= spacing) {
      return false;
    }
    if (mine == null || mine['mark'] != mark) {
      _write(exec, {
        ...c,
        'execution_id': exec,
        'deferred': {
          ...seen,
          observer: {'mark': mark, 'at': at.toIso8601String()},
        },
      });
    }
    return true;
  });

  /// Claims the review of [exec] for [holder], checked by [observer].
  /// - Free (or given up): granted with a new generation.
  /// - Held by the same holder: granted, same generation (a later run of
  ///   the same path continues it; the first decision recorded wins). A
  ///   conversation checking while the agent's delivery holds the claim is
  ///   that delivery being answered: also a continuation.
  /// - Held by the other holder: granted (a takeover, new generation) only
  ///   when [observer] saw no progress between its previous check and this
  ///   one. [observeSpacing] is how far apart those checks must be, for an
  ///   observer that checks far more often than the holder works (the
  ///   agent); it is never an expiry.
  /// - A recorded review: never granted.
  ///
  /// The handoff agent passes [owner] (`event_id`, `pid`): a local claim
  /// filed by this handoff, or by an earlier agent process that is gone,
  /// is its own and continues (it never blocks itself); one held by a
  /// different live local process is not. The agent's own retries are not
  /// review progress (only a conversation's or task's checks and evidence
  /// fetches are), so a delivery that keeps failing can be taken over.
  ClaimResult claim(
    String exec,
    String holder, {
    required String observer,
    String? eventId,
    Duration observeSpacing = Duration.zero,
    Map<String, Object?>? owner,
    bool localIsWaiting = false,
    String? route,
  }) => StateLock.run('$_dir/$exec.lock', () {
    final c = read(exec);
    final at = now.toIso8601String();
    final gen = (c['generation'] as int?) ?? 0;
    // A local handoff that cannot deliver now (Mac locked or asleep,
    // Chrome closed, a draft, a failing send) holds its claim without
    // reviewing anything; the one-shot GitHub-triggered task may take it
    // over at once (fenced: the agent's token is then stale, and the agent
    // takes the claim back when it can deliver and the task did nothing).
    if (c['state'] == 'claimed' &&
        ownerOf(c) == local &&
        holder == eventTask &&
        localIsWaiting) {
      final next = _granted(
        c,
        exec,
        holder,
        observer,
        gen + 1,
        at,
        eventId,
        note:
            'taken over from the waiting local handoff (generation $gen): '
            'it cannot deliver now',
        owner: owner,
        route: route,
      );
      return ClaimResult(granted: true, claim: next, tookOver: true);
    }
    if (c['state'] == 'reviewed') {
      return ClaimResult(granted: false, claim: c, reason: 'already reviewed');
    }
    final current = ownerOf(c);
    if (c['state'] == 'claimed' &&
        current == local &&
        holder == local &&
        observer == localAgent) {
      final o = (c['owner'] as Map?)?.cast<String, Object?>();
      final other = o?['pid'] as int?;
      if (other != null && other != owner?['pid'] && _alive(other)) {
        return ClaimResult(
          granted: false,
          claim: c,
          reason: 'held by another local handoff process (pid $other)',
        );
      }
      final resumed = other != owner?['pid'];
      final next = {
        ...c,
        'owner': ?owner,
        if (resumed)
          'history': _history(c, {
            'at': at,
            'event': 'continued by its handoff',
            'holder': local,
            'generation': gen,
            'note': 'agent pid ${owner?['pid']} (was ${other ?? 'unrecorded'})',
          }),
      };
      if (resumed) _write(exec, next);
      return ClaimResult(granted: true, claim: next);
    }
    // Two event-triggered tasks share the event_task holder but are separate
    // runs (the MCP event and the GitHub pull request): one never renews,
    // and so never shares, the other's claim.
    final held = _routeOf(c);
    final otherEventTask =
        holder == eventTask && route != null && held != null && held != route;
    if (c['state'] == 'claimed' &&
        !otherEventTask &&
        (current == holder || (current == local && holder == chat))) {
      final next = {...c, 'renewed_at': at, 'renewed_by': observer};
      _write(exec, next);
      return ClaimResult(granted: true, claim: next);
    }
    if (c['state'] == 'claimed' &&
        current == eventTask &&
        c['grant_mark'] != null &&
        activity(exec, c) == c['grant_mark']) {
      final next = _granted(
        c,
        exec,
        holder,
        observer,
        gen + 1,
        at,
        eventId,
        note:
            'taken over from the event-triggered task (generation $gen): '
            'no review progress since its claim',
        owner: owner,
        route: route,
      );
      return ClaimResult(granted: true, claim: next, tookOver: true);
    }
    if (c['state'] == 'claimed') {
      final mark = activity(exec, c);
      final seen = ((c['observed'] as Map?) ?? const {})
          .cast<String, Object?>();
      final mine = (seen[observer] as Map?)?.cast<String, Object?>();
      final spaced =
          mine != null &&
          now.difference(DateTime.parse('${mine['at']}')) >= observeSpacing;
      if (mine != null && mine['mark'] == mark && spaced) {
        final next = _granted(
          c,
          exec,
          holder,
          observer,
          gen + 1,
          at,
          eventId,
          note:
              'taken over from $current (generation $gen): no review '
              'progress between two checks by $observer',
          owner: owner,
          route: route,
        );
        return ClaimResult(granted: true, claim: next, tookOver: true);
      }
      if (mine == null || mine['mark'] != mark) {
        // First sight of this state (or the holder progressed since).
        _write(exec, {
          ...c,
          'observed': {
            ...seen,
            observer: {'mark': mark, 'at': at},
          },
        });
      }
      return ClaimResult(
        granted: false,
        claim: read(exec),
        reason: 'held by $current',
      );
    }
    final next = _granted(
      c,
      exec,
      holder,
      observer,
      gen + 1,
      at,
      eventId,
      owner: owner,
      route: route,
    );
    return ClaimResult(granted: true, claim: next);
  });

  /// The route declared by the caller of [c]'s latest grant (null for
  /// claims recorded before routes were).
  static String? _routeOf(Map<String, Object?> c) =>
      ((c['history'] as List?) ?? const [])
              .whereType<Map>()
              .where(
                (h) => h['event'] == 'claimed' || h['event'] == 'taken over',
              )
              .lastOrNull?['route']
          as String?;

  /// Who holds [c]. Claims made before conversations were their own holder
  /// recorded a conversation's claim as [local] claimed by a conversation.
  static String? ownerOf(Map<String, Object?> c) =>
      c['holder'] == local && c['claimed_by'] == conversation
      ? chat
      : c['holder'] ==
            'github_event' // its first name (2026-10-26)
      ? eventTask
      : c['holder'] as String?;

  Map<String, Object?> _granted(
    Map<String, Object?> c,
    String exec,
    String holder,
    String observer,
    int gen,
    String at,
    String? eventId, {
    String? note,
    Map<String, Object?>? owner,
    String? route,
  }) {
    final next = <String, Object?>{
      ...c,
      'execution_id': exec,
      'event_id': eventId ?? c['event_id'],
      'state': 'claimed',
      'holder': holder,
      'generation': gen,
      'claimed_at': at,
      'claimed_by': observer,
      'owner': owner,
      'renewed_at': null,
      'renewed_by': null,
      'observed': const <String, Object?>{},
      'history': _history(c, {
        'at': at,
        'event': note == null ? 'claimed' : 'taken over',
        'holder': holder,
        'generation': gen,
        'by': observer,
        'route': ?route,
        'note': ?note,
      }),
    };
    // What "no progress" looks like for a one-shot GitHub-triggered task.
    next['grant_mark'] = holder == eventTask ? activity(exec, next) : null;
    _write(exec, next);
    return next;
  }

  /// The holder gives the claim up (its delivery was not submitted), so
  /// the other path may review at once. Generation-checked.
  void release(String exec, String why, {required String holder, int? token}) =>
      StateLock.run('$_dir/$exec.lock', () {
        final c = read(exec);
        if (c['state'] != 'claimed' || ownerOf(c) != holder) return;
        if (token != null && c['generation'] != token) return;
        _write(exec, {
          ...c,
          'state': 'free',
          'observed': const <String, Object?>{},
          'history': _history(c, {
            'at': now.toIso8601String(),
            'event': 'released',
            'holder': holder,
            'generation': c['generation'],
            'note': why,
          }),
        });
      });

  /// Records a review decision through [write], fenced:
  /// - with [token], only the current holder's live generation may decide;
  ///   anything else throws [StaleReviewToken] and nothing is written;
  /// - without a token (a manual decision), it is accepted and moves the
  ///   generation on, so any earlier token is rejected afterwards.
  /// The claim then reads `reviewed` (`free` for not_reviewed).
  T decide<T>(
    String exec, {
    required int? token,
    required String status,
    required T Function() write,
  }) => StateLock.run('$_dir/$exec.lock', () {
    final c = read(exec);
    final gen = (c['generation'] as int?) ?? 0;
    if (token != null && (c['state'] != 'claimed' || gen != token)) {
      throw StaleReviewToken(
        'review_token $token is no longer valid for $exec '
        '(${c['state'] == 'reviewed' ? 'a review was already recorded with generation $gen' : 'current generation $gen, ${c['state'] ?? 'unclaimed'}${c['holder'] == null ? '' : ' by ${c['holder']}'}'}). '
        'Nothing was recorded. Call get_pending_handoff for the current state.',
      );
    }
    final r = write();
    // One review has ONE identity. The completion record stamps its own clock; the claim adopts that stamp instead of
    // reading a second clock a few hundred microseconds later, which made the same review carry two different versions.
    final Object? recorded = r;
    Object? stamped;
    if (recorded is Map) stamped = (recorded['review'] as Map?)?['at'];
    final at = (stamped is String && stamped.isNotEmpty) ? stamped : now.toIso8601String();
    final next = token ?? gen + 1;
    _write(exec, {
      ...c,
      'execution_id': exec,
      'state': status == 'not_reviewed' ? 'free' : 'reviewed',
      'generation': next,
      'observed': const <String, Object?>{},
      'reviewed': status == 'not_reviewed'
          ? null
          : {
              'status': status,
              'at': at,
              'generation': next,
              'holder': token == null ? null : c['holder'],
              'tokened': token != null,
            },
      'history': _history(c, {
        'at': at,
        'event': 'review recorded: $status',
        'generation': next,
        'holder': token == null ? 'untokened decision' : c['holder'],
      }),
    });
    return r;
  });

  /// Separate CAS for a narrow metadata amendment, never a reused review token.
  T amendReviewed<T>(String exec,{required int expectedGeneration,required String amendmentId,required T Function() write})=>StateLock.run('$_dir/$exec.lock',(){
    final c=read(exec),gen=(read(exec)['generation'] as int?)??0;
    if(c['state']!='reviewed'||gen!=expectedGeneration)throw StaleReviewToken('The recorded review generation changed; refresh before amending metadata.');
    final result=write();
    _write(exec,{...c,'generation':gen+1,'history':_history(c,{'at':now.toIso8601String(),'event':'review metadata amended','generation':gen+1,'amendment_id':amendmentId})});
    return result;
  });

  /// The history is kept whole: every claim, takeover, release and
  /// decision of this execution.
  List<Object?> _history(Map<String, Object?> c, Map<String, Object?> entry) =>
      [...((c['history'] as List?) ?? const []), entry];

  void _write(String exec, Map<String, Object?> j) {
    guardWrite(_path(exec));
    writeAtomic(_path(exec), const JsonEncoder.withIndent(' ').convert(j));
  }
}

/// [cloudFallbackStatus] with the `chatgpt_handoff` settings of the bridge
/// config (`cloud_fallback_task`, `cloud_check_minutes`).
Map<String, Object?> cloudFallbackFor(
  String stateDir,
  Map<String, dynamic>? handoff,
) => cloudFallbackStatus(
  stateDir,
  declared: handoff?['cloud_fallback_task'] == true,
  checkInterval: Duration(
    minutes: (handoff?['cloud_check_minutes'] as num?)?.toInt() ?? 60,
  ),
);

/// The scheduled-task fallback as the bridge has observed it: only calls it
/// actually received (get_pending_handoff with source scheduled_task) and
/// reviews recorded while a scheduled task held the claim count as
/// evidence. `status` (a display classification; nothing is blocked or
/// discarded by it): not_configured, configured_unverified, available, or
/// unavailable when no check arrived for more than two of the user's check
/// intervals ([checkInterval], `cloud_check_minutes`). An unavailable
/// fallback is optional: it never means the review itself is blocked.
Map<String, Object?> cloudFallbackStatus(
  String stateDir, {
  required bool declared,
  DateTime? now,
  Duration checkInterval = const Duration(minutes: 60),
}) {
  final at = now ?? DateTime.now().toUtc();
  Map<String, Object?> poll = const {};
  try {
    final h = jsonDecode(File('$stateDir/handoff.json').readAsStringSync());
    final polls = ((h as Map)['polls'] as Map?) ?? const {};
    // A ChatGPT Work task checks as scheduled_task or, following the event
    // instructions, as mcp_event: both are cloud checks.
    var count = 0;
    for (final source in const ['scheduled_task', 'mcp_event']) {
      final p = (polls[source] as Map? ?? const {}).cast<String, Object?>();
      count += (p['count'] as num?)?.toInt() ?? 0;
      if ('${p['last_at'] ?? ''}'.compareTo('${poll['last_at'] ?? ''}') > 0) {
        poll = p;
      }
    }
    if (poll.isNotEmpty) poll = {...poll, 'count': count};
  } catch (_) {
    // No checks recorded yet.
  }
  final last = DateTime.tryParse('${poll['last_at']}');
  final claims = ReviewClaims(stateDir, clock: () => at);
  String? lastReview;
  final active = <Map<String, Object?>>[];
  for (final c in claims.all()) {
    final reviewed = c['reviewed'] as Map?;
    if ((reviewed?['holder'] == ReviewClaims.cloud ||
            reviewed?['holder'] == ReviewClaims.eventTask) &&
        '${reviewed!['at']}'.compareTo(lastReview ?? '') > 0) {
      lastReview = '${reviewed['at']}';
    }
    if (c['state'] == 'claimed') {
      active.add({
        'execution_id': c['execution_id'],
        'holder': c['holder'],
        'generation': c['generation'],
        'claimed_at': c['claimed_at'],
      });
    }
  }
  final String status;
  final String reason;
  if (last != null && at.difference(last) <= checkInterval * 2) {
    status = 'available';
    reason = lastReview == null
        ? 'checks arrive (read access observed); no review recorded by a '
              'scheduled task yet'
        : 'checks arrive and it has recorded reviews';
  } else if (last != null) {
    status = 'unavailable';
    reason =
        'no scheduled-task check for ${at.difference(last).inMinutes} min '
        '(paused task, plan limit, or the plugin is unavailable to tasks); '
        'pending reviews stay discoverable';
  } else if (declared) {
    status = 'configured_unverified';
    reason = 'set up, but no scheduled-task check has reached the bridge yet';
  } else {
    status = 'not_configured';
    reason = 'no scheduled-task check has ever reached the bridge';
  }
  return {
    'status': status,
    'reason': reason,
    'declared': declared,
    'last_check_at': poll['last_at'],
    'checks': poll['count'] ?? 0,
    'last_review_at': lastReview,
    'active_claims': active,
  };
}
