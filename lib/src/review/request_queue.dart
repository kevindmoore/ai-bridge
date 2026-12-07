import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../config.dart' show Governance;
import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../log.dart';
import '../security/redact.dart';
import 'automation.dart';
import 'canonical.dart';
import 'owner_authorizations.dart' show OwnerAuthorizations, protectedCategories;

/// The owner's requests for a project, kept in the project's automation record next to the single
/// `planned` plan (an additive `queue` list). The queue only orders and states requests:
///
/// - A request is an immutable record (title, full text, who and when, the predecessor it was made
///   behind) with its own hash. Cancelling, undoing or promoting never edits it.
/// - Queuing grants nothing. A request launches only through the reviewer's existing proposal path:
///   `propose_next_assignment` with `queue_id` calls [promoteInState] inside the project lock, and the
///   plan it writes goes through the same review, approval and authorization gates as any plan.
/// - Promotion is ONE atomic write: the plan and the request's link to it are committed together, or
///   neither is. The request's effective state is derived from the plan it links to, so a plan that is
///   withdrawn, rejected or replaced (a correction goes first) returns the request to the waiting list
///   in its place, and a plan that really launched is never offered again.
/// - A request the reviewer carried out without naming its queue_id is `fulfilled` only when the Bridge proves the link
///   ([unlinkedFulfillment]): a launched plan made after it, whose assignment is the request's exact text, ran as an
///   execution whose prompt has that hash and completed. The request record and its history stay unchanged; a link
///   that cannot be proven leaves it waiting and is reported with the request, never assumed.
/// - Every mutation is one read-modify-write under the project lock, so cancel, undo and promotion
///   cannot interleave: whichever commits first wins, and the other is refused with a plain reason.
class RequestQueue {
  RequestQueue(
    this.control, {
    DateTime Function()? now,
    this.undoWindow = const Duration(minutes: 10),
    this.maxWaiting = 50,
  }) : _now = now ?? DateTime.now;

  final AutomationControl control;
  final DateTime Function() _now;

  /// How long a cancelled request can be restored.
  final Duration undoWindow;
  final int maxWaiting;

  static const _maxText = 20000;

  DateTime _utc() => _now().toUtc();

  static List<Map<String, Object?>> _entries(Map<String, Object?> s) => [
    for (final e in (s['queue'] as List?) ?? const []) (e as Map).cast<String, Object?>(),
  ];

  /// The hash of the immutable request (never changes for an entry). What the request declares about itself (its
  /// protected operations and the owner decisions it depends on) is part of it when given; older requests hash as before.
  static String proposalHash(Map<String, Object?> e) => canonicalSha256({
    'title': e['title'],
    'text': e['text'],
    'added_at': e['added_at'],
    'added_by': e['added_by'],
    'request_id': e['request_id'],
    'follows_execution_id': e['follows_execution_id'],
    'protected_operations': ?e['protected_operations'],
    'depends_on_decisions': ?e['depends_on_decisions'],
  });

  /// The version a client must name to act on an entry: it changes with every state change.
  static String versionOf(Map<String, Object?> e) => canonicalSha256({
    'proposal': e['proposal_sha256'],
    'state': e['state'],
    'history': e['history'],
  });

  Map<String, Object?> _entry(Map<String, Object?> s, String queueId) {
    for (final e in _entries(s)) {
      if (e['queue_id'] == queueId) return e;
    }
    throw StateError('That request is no longer in the queue. Refresh the list.');
  }

  /// The stored request [queueId] (immutable text and hash), or a plain error.
  Map<String, Object?> find(String project, String queueId) => _entry(control.read(project), queueId);

  /// `waiting`, `planned` (a proposal exists and has not started), `running`, `started` (its plan
  /// launched and has finished), `fulfilled` (carried out by a proven unlinked plan, see [unlinkedFulfillment]) or
  /// `cancelled`. Derived from the plan the request links to.
  String effective(String project, Map<String, Object?> s, Map<String, Object?> e) {
    final state = e['state'];
    if (state == 'cancelled') return 'cancelled';
    if (state == 'waiting') {
      final f = unlinkedFulfillment(project, s, e);
      return f == null || f.problem != null ? 'waiting' : f.running ? 'running' : 'fulfilled';
    }
    final id = e['proposal_id'];
    final current = s['planned'] as Map?;
    Map? plan;
    var inHistory = false;
    if (current != null && current['proposal_id'] == id) {
      plan = current;
    } else {
      for (final p in (s['proposal_history'] as List?) ?? const []) {
        if (p is Map && p['proposal_id'] == id) {
          plan = p;
          inHistory = true;
        }
      }
    }
    if (plan == null) return 'started'; // unknown plan: never offered again
    final status = '${plan['status']}';
    if (status == 'launched' || status == 'started') {
      final execution = plan['execution_id'];
      return control.manager.activeFor(project)?.id == execution ? 'running' : 'started';
    }
    if (status == 'planned' && !inHistory) return 'planned';
    return 'waiting'; // withdrawn, rejected, replaced (for example by a correction): back in line
  }

  /// The launched plan that carried out the waiting request [e] although it does not name it (the reviewer proposed the
  /// request's text directly instead of with its queue_id), with why that link is not proven (`problem`), or null when
  /// no launched plan made after the request has its title or text. The link is proven only when the plan is not linked
  /// to any queued request, its assignment is the request's exact text, its hash is that text's sha256, and its
  /// execution in this project ran exactly that prompt (recorded hash and retained prompt file) and completed, or is
  /// still running. Reads only.
  ({Map plan, String? executionId, bool running, String? problem})? unlinkedFulfillment(
    String project,
    Map<String, Object?> s,
    Map<String, Object?> e,
  ) {
    final added = DateTime.tryParse('${e['added_at']}');
    final claimed = {for (final x in _entries(s)) if (x['proposal_id'] != null) x['proposal_id']};
    final candidates = [
      for (final p in [...?(s['proposal_history'] as List?), ?s['planned']])
        if (p is Map &&
            const ['launched', 'started'].contains(p['status']) &&
            p['queued_request'] == null &&
            !claimed.contains(p['proposal_id']) &&
            added != null &&
            (DateTime.tryParse('${p['at']}')?.isAfter(added) ?? false) &&
            (p['assignment'] == e['text'] || p['objective'] == e['title']))
          p,
    ]..sort((a, b) => '${a['at']}'.compareTo('${b['at']}'));
    if (candidates.isEmpty) return null;
    final plan = candidates.first;
    final id = plan['execution_id'] as String?;
    ({Map plan, String? executionId, bool running, String? problem}) unproven(String why) =>
        (plan: plan, executionId: id, running: false, problem: why);
    final textSha = sha256.convert(utf8.encode('${e['text']}')).toString();
    if (plan['assignment'] != e['text']) {
      return unproven('Plan ${plan['proposal_id']} has the request\'s title but a different assignment text.');
    }
    if (plan['sha256'] != textSha) return unproven('Plan ${plan['proposal_id']} does not hash to the request text.');
    final x = id == null ? null : control.manager.get(id);
    if (x == null || x.projectId != project) return unproven('Plan ${plan['proposal_id']} names no execution of this project.');
    String? fileSha;
    try {
      fileSha = sha256.convert(File(x.promptPath).readAsBytesSync()).toString();
    } catch (_) {}
    if (x.promptSha256 != textSha || fileSha != textSha) {
      return unproven('${x.id} did not run the request\'s exact text (its prompt hash differs or its prompt file is missing).');
    }
    if (isActive(x.state)) return (plan: plan, executionId: x.id, running: true, problem: null);
    if (x.state != ExecutionState.completed) return unproven('${x.id} ran the request\'s text but ended ${x.state.name}.');
    return (plan: plan, executionId: x.id, running: false, problem: null);
  }

  /// Which promotion attempt the next proposal of [queueId] is: a retry after a lost answer (its plan is
  /// still planned) is the SAME attempt and so recognized, while a proposal after a withdrawal is a new
  /// one with its own plan identity.
  int attemptFor(String project, String queueId) {
    final s = control.read(project);
    final e = _entry(s, queueId);
    final promotions = (e['history'] as List).where((h) => (h as Map)['state'] == 'promoted').length;
    return effective(project, s, e) == 'planned' ? promotions - 1 : promotions;
  }

  /// Whether the plan [e] links to is the one it was promoted into, with the same request hash.
  static bool linkVerified(Map<String, Object?> s, Map<String, Object?> e) {
    final id = e['proposal_id'];
    final plans = [?(s['planned'] as Map?), for (final p in (s['proposal_history'] as List?) ?? const []) if (p is Map) p];
    for (final p in plans) {
      if (p['proposal_id'] != id) continue;
      final link = p['queued_request'];
      return link is Map &&
          link['queue_id'] == e['queue_id'] &&
          link['request_sha256'] == e['proposal_sha256'] &&
          e['plan_sha256'] == p['sha256'];
    }
    return false;
  }

  Map<String, Object?> _run(
    String project,
    Map<String, Object?> Function(Map<String, Object?> state, List<Map<String, Object?>> entries, void Function(List<Map<String, Object?>>) save) body,
  ) {
    late Map<String, Object?> result;
    control.mutateState(project, (s) {
      List<Map<String, Object?>>? updated;
      result = body(s, _entries(s), (list) => updated = list);
      return updated == null ? null : {...s, 'queue': updated};
    });
    return result;
  }

  /// Adds a waiting request. Idempotent on [requestId]: a repeated submission returns the stored
  /// request and changes nothing.
  Map<String, Object?> enqueue(
    String project, {
    required String title,
    required String text,
    required String requestId,
    required Map<String, Object?> caller,
    // What the request declares it needs: protected operations (keys of protectedCategories) and the owner decisions
    // it depends on. Such a request never starts by itself; it waits for the owner (see [autoStart]).
    List<String> protectedOperations = const [],
    List<String> dependsOnDecisions = const [],
  }) {
    final who = OwnerAuthorizations.identity(caller);
    final unknown = protectedOperations.where((o) => !protectedCategories.containsKey(o)).toList();
    if (unknown.isNotEmpty) {
      throw ArgumentError('Unknown protected operation ${unknown.join(', ')}; use one of ${protectedCategories.keys.join(', ')}.');
    }
    final cleanTitle = redact(title.trim()), cleanText = text.trim();
    if (cleanTitle.length < 3 || cleanTitle.length > 120) {
      throw ArgumentError('Give the request a short title (3 to 120 characters).');
    }
    if (cleanText.length < 10 || cleanText.length > _maxText) {
      throw ArgumentError('Describe the request (10 to $_maxText characters).');
    }
    if (requestId.trim().length < 8) throw ArgumentError('A request id is required.');
    return _run(project, (s, entries, save) {
      final repeat = entries.where((e) => e['request_id'] == requestId).firstOrNull;
      if (repeat != null) {
        if (repeat['title'] != cleanTitle || repeat['text'] != cleanText) {
          throw StateError(
            'This request id was already used for a different request. Nothing was changed; use a new request id for different text.',
          );
        }
        return {...repeat, 'version': versionOf(repeat), 'unchanged': true};
      }
      if (entries.where((e) => effective(project, s, e) == 'waiting').length >= maxWaiting) {
        throw StateError('The queue is full ($maxWaiting waiting requests). Cancel one first.');
      }
      final at = _utc().toIso8601String();
      final position = entries.fold<int>(0, (m, e) => (e['position'] as int) > m ? e['position'] as int : m) + 1;
      final entry = <String, Object?>{
        'queue_id': 'req_${canonicalSha256([project, requestId]).substring(0, 16)}',
        'position': position,
        'state': 'waiting',
        'title': cleanTitle,
        'text': cleanText,
        'added_at': at,
        'added_by': who,
        'request_id': requestId,
        'follows_execution_id': control.manager.activeFor(project)?.id,
        if (protectedOperations.isNotEmpty) 'protected_operations': ([...protectedOperations.toSet()]..sort()),
        if (dependsOnDecisions.isNotEmpty) 'depends_on_decisions': ([...dependsOnDecisions.toSet()]..sort()),
      };
      entry['proposal_sha256'] = proposalHash(entry);
      entry['history'] = [
        {'at': at, 'state': 'waiting', 'by': who, 'request_id': requestId},
      ];
      save([...entries, entry]);
      log('Request ${entry['queue_id']} queued for $project (position $position).');
      return {...entry, 'version': versionOf(entry)};
    });
  }

  /// Cancels exactly one waiting request, keeping it in the history. Refused (nothing changed) for
  /// a stale [version], or a request that already has a proposal or has started.
  Map<String, Object?> cancel(
    String project,
    String queueId, {
    required String version,
    required String requestId,
    required Map<String, Object?> caller,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    return _run(project, (s, entries, save) {
      final e = _entry(s, queueId);
      final last = (e['history'] as List).last as Map;
      if (e['state'] == 'cancelled' && last['request_id'] == requestId) {
        return {...e, 'version': versionOf(e), 'unchanged': true};
      }
      final now = effective(project, s, e);
      if (now == 'planned') {
        throw StateError(
          'This request already has a proposal, so it was not cancelled. Withdraw the planned proposal first.',
        );
      }
      if (now == 'running' || now == 'started') {
        throw StateError(
          'This request has already started, so it was not cancelled. To stop the running task, use the running-task controls.',
        );
      }
      if (now == 'cancelled') throw StateError('This request was already cancelled.');
      if (now == 'fulfilled') {
        throw StateError(
          'This request was already carried out by ${unlinkedFulfillment(project, s, e)!.executionId}, so it was not cancelled.',
        );
      }
      if (versionOf(e) != version) {
        throw StateError('This request changed since you opened it. Refresh the list before cancelling.');
      }
      final at = _utc();
      final next = {
        ...e,
        'state': 'cancelled',
        'restore_until': at.add(undoWindow).toIso8601String(),
        'history': [
          ...(e['history'] as List),
          {'at': at.toIso8601String(), 'state': 'cancelled', 'by': who, 'request_id': requestId},
        ],
      };
      save([for (final x in entries) x['queue_id'] == queueId ? next : x]);
      log('Request $queueId of $project cancelled by the owner (nothing else touched).');
      return {...next, 'version': versionOf(next)};
    });
  }

  /// Undo within [undoWindow]: restores the same request to its original place. It restores
  /// position only; it carries and grants no approval or authorization.
  Map<String, Object?> restore(
    String project,
    String queueId, {
    required String version,
    required String requestId,
    required Map<String, Object?> caller,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    return _run(project, (s, entries, save) {
      final e = _entry(s, queueId);
      final last = (e['history'] as List).last as Map;
      if (e['state'] == 'waiting' && last['request_id'] == requestId) {
        return {...e, 'version': versionOf(e), 'unchanged': true};
      }
      if (e['state'] != 'cancelled') throw StateError('Only a cancelled request can be restored.');
      if (versionOf(e) != version) {
        throw StateError('This request changed since you opened it. Refresh the list.');
      }
      final until = DateTime.tryParse('${e['restore_until']}');
      if (until == null || !_utc().isBefore(until)) {
        throw StateError('The undo time (${undoWindow.inMinutes} minutes) has passed. Add the request again.');
      }
      if (proposalHash(e) != e['proposal_sha256']) {
        throw StateError('This request no longer matches what was saved, so it cannot be restored.');
      }
      final next = {
        for (final k in e.keys)
          if (k != 'restore_until') k: e[k],
        'state': 'waiting',
        'history': [
          ...(e['history'] as List),
          {'at': _utc().toIso8601String(), 'state': 'waiting', 'by': who, 'request_id': requestId},
        ],
      };
      save([for (final x in entries) x['queue_id'] == queueId ? next : x]);
      return {...next, 'version': versionOf(next)};
    });
  }

  /// Moves one WAITING request up, down or to a place in the waiting list (1 = next). Only the order of waiting
  /// requests changes: their texts, hashes and every other request stay as they are; the moved request's history
  /// records the move. Refused (nothing changed) for a stale [version] and for a request that has a proposal, has
  /// started or was cancelled. Idempotent on [requestId].
  Map<String, Object?> move(
    String project,
    String queueId, {
    required String version,
    required String requestId,
    required Map<String, Object?> caller,
    String? direction,
    int? toPosition,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    if ((direction == null) == (toPosition == null) || (direction != null && direction != 'up' && direction != 'down')) {
      throw ArgumentError('Say where to move the request: direction "up" or "down", or a position (1 is next).');
    }
    return _run(project, (s, entries, save) {
      final e = _entry(s, queueId);
      final last = (e['history'] as List).last as Map;
      if (last['request_id'] == requestId && last['moved_to'] != null) {
        return {...e, 'version': versionOf(e), 'unchanged': true};
      }
      final now = effective(project, s, e);
      if (now == 'planned') throw StateError('This request already has a proposal, so its place cannot change.');
      if (now == 'running' || now == 'started' || now == 'fulfilled') {
        throw StateError('This request has already started, so its place cannot change.');
      }
      if (now != 'waiting') throw StateError('Only a waiting request can be moved.');
      if (versionOf(e) != version) throw StateError('This request changed since you opened it. Refresh the list.');
      int byPosition(Map<String, Object?> a, Map<String, Object?> b) => (a['position'] as int).compareTo(b['position'] as int);
      final waiting = entries.where((x) => effective(project, s, x) == 'waiting').toList()..sort(byPosition);
      final from = waiting.indexWhere((x) => x['queue_id'] == queueId);
      final to = (toPosition != null ? toPosition - 1 : direction == 'up' ? from - 1 : from + 1).clamp(0, waiting.length - 1);
      if (to == from) {
        throw StateError(
          from == 0 && (direction == 'up' || toPosition != null) ? 'This request is already next in line.' : 'This request is already in that place.',
        );
      }
      // The waiting requests keep the same set of position numbers, reassigned in the new order: no other request's
      // record changes except its position.
      final slots = [for (final x in waiting) x['position'] as int];
      final order = [...waiting]..removeAt(from);
      order.insert(to, e);
      final at = _utc().toIso8601String();
      final newPosition = {for (final (i, x) in order.indexed) '${x['queue_id']}': slots[i]};
      Map<String, Object?>? moved;
      final updated = [
        for (final x in entries)
          if (x['queue_id'] == queueId)
            moved = {
              ...x,
              'position': newPosition[queueId],
              'history': [
                ...(x['history'] as List),
                {'at': at, 'state': 'waiting', 'by': who, 'request_id': requestId, 'moved_from': from + 1, 'moved_to': to + 1},
              ],
            }
          else if (newPosition.containsKey('${x['queue_id']}'))
            {...x, 'position': newPosition['${x['queue_id']}']}
          else
            x,
      ];
      save(updated);
      log('Request $queueId of $project moved from place ${from + 1} to ${to + 1} by the owner.');
      final done = moved!;
      return {...done, 'version': versionOf(done)};
    });
  }

  /// Whether the next waiting request of a simple-governance project starts by itself now (2026-11-23: asking for
  /// something to be queued is the owner's approval to run it). Null when it does not apply: no waiting request, or a
  /// project with standard governance (unchanged: the reviewer proposes it). Otherwise `eligible`, or why it waits and
  /// whether the owner is the one who acts (`owner`). Only work the owner already approved by queuing it starts: a
  /// request that declares a protected operation or an owner decision, one added without a verified owner identity,
  /// or one whose review raised an owner decision waits for the owner. Reads only.
  ({bool eligible, String? reason, bool owner, Map<String, Object?> entry})? autoStart(String project, [Map<String, Object?>? state]) {
    final s = state ?? control.read(project);
    final config = control.manager.config.project(project);
    if (config == null || config.governance != Governance.simple) return null;
    final waiting = _entries(s).where((x) => effective(project, s, x) == 'waiting').toList()
      ..sort((a, b) => (a['position'] as int).compareTo(b['position'] as int));
    if (waiting.isEmpty) return null;
    final e = waiting.first;
    ({bool eligible, String? reason, bool owner, Map<String, Object?> entry}) wait(String why, {bool owner = false}) =>
        (eligible: false, reason: why, owner: owner, entry: e);
    if (control.blocker(project) != null) return wait('Automation is paused or stopped; it starts when you resume.', owner: true);
    final ops = [for (final o in (e['protected_operations'] as List?) ?? const []) protectedCategories['$o'] ?? '$o'];
    if (ops.isNotEmpty) {
      return wait('It includes ${ops.join(' and ')}, which needs your approval before it starts. Approve it in the Approval Center or ask the reviewer to propose it.', owner: true);
    }
    final added = e['added_by'];
    if (added is! Map || added['authenticated'] != true) {
      return wait('It was added without a verified owner identity, so it does not start by itself. Ask the reviewer to propose it.', owner: true);
    }
    if (proposalHash(e) != e['proposal_sha256']) {
      return wait('The saved request no longer matches what was recorded, so it does not start. Add it again.', owner: true);
    }
    // A launched plan with this request's title or text may already have carried it out, but the Bridge could not
    // prove it: never start it a second time by itself; the reviewer checks it.
    final maybeDone = unlinkedFulfillment(project, s, e);
    if (maybeDone != null) {
      return wait('It may already have been carried out by ${maybeDone.executionId ?? 'an earlier run'}, so it does not start again by itself; the reviewer checks it.');
    }
    final blocked = _notEligible(project, s);
    if (blocked != null) return wait(blocked);
    final cont = control.continuation.evaluate(project);
    if (cont != null) {
      if (cont.review['status'] != 'reviewed' || cont.review['acceptance_met'] != true) {
        return wait('The last task\'s review did not accept it, so the reviewer decides what runs next.');
      }
      final open = control.autonomy?.decisions?.open(project) ?? const [];
      final depends = {for (final d in (e['depends_on_decisions'] as List?) ?? const []) '$d'};
      final raised = open.where((d) => d['execution_id'] == cont.predecessor.id || depends.contains(d['id'])).firstOrNull;
      if (raised != null) {
        return wait('It waits for your decision: ${'${raised['operation'] ?? 'an open decision'}'.split('\n').first}', owner: true);
      }
      final block = cont.block;
      if (block != null) {
        const ownerCodes = {'owner_recovery', 'owner_judgment', 'protected_operation', 'effort_workspace'};
        return wait('It waits: ${block.reason}', owner: ownerCodes.contains(block.code));
      }
    }
    return (eligible: true, reason: null, owner: false, entry: e);
  }

  /// Why the first waiting request cannot be proposed yet, or null when it can. Checked by the
  /// reviewer's view and again, inside the lock, by [promoteInState].
  String? _notEligible(String project, Map<String, Object?> s) {
    if (control.manager.activeFor(project) != null) return 'A task is running; the next request waits for it.';
    final plan = s['planned'] as Map?;
    if (plan != null && plan['status'] == 'planned') {
      return 'A proposal is already planned (for example a correction); it goes first.';
    }
    final cont = control.continuation.evaluate(project);
    if (cont == null) return null; // nothing to follow yet: the first proposal of a project
    if (!cont.reviewed) return 'Waiting for the independent review of the last task.';
    if (cont.successor != null) return 'The last task\'s next cycle already started.';
    if (cont.kind == 'correction') return 'The review asks for a correction first; the request waits for it.';
    return null;
  }

  /// THE atomic promotion core. Called by `propose` inside the project lock with the record it is
  /// about to write: validates the request (still waiting, the first in line, unchanged hash) and the
  /// gates, and returns the new queue list that must be written in the SAME write as the plan. Throws
  /// `StateError` (nothing written) when any check fails.
  List<Map<String, Object?>> promoteInState(
    String project,
    Map<String, Object?> state,
    String queueId, {
    required String proposalId,
    required String planSha,
  }) {
    final entries = _entries(state);
    final e = _entry(state, queueId);
    final now = effective(project, state, e);
    if (now == 'cancelled') throw StateError('This request was cancelled and cannot start.');
    if (now == 'fulfilled') {
      throw StateError('This request was already carried out by ${unlinkedFulfillment(project, state, e)!.executionId}; it is not proposed again.');
    }
    if (now != 'waiting') throw StateError('This request already has a proposal or has started.');
    if (proposalHash(e) != e['proposal_sha256']) {
      throw StateError('The saved request changed; it is held for the owner to re-enter.');
    }
    final first = entries.where((x) => effective(project, state, x) == 'waiting').toList()
      ..sort((a, b) => (a['position'] as int).compareTo(b['position'] as int));
    if (first.first['queue_id'] != queueId) throw StateError('An earlier request is waiting first.');
    final blocked = _notEligible(project, state);
    if (blocked != null) throw StateError(blocked);
    final at = _utc().toIso8601String();
    // E (2026-11-25): failed checks of the run this request follows that the Bridge itself verified as covered by a later
    // passing check of the same run on the same files. They never held the request; the history says so, with the check
    // and the time. An owner's own mark is not "automatic" and is not listed here.
    final cont = control.continuation.evaluate(project);
    final cleared = [
      for (final r in ((cont?.recordOfPredecessor['verification'] as Map?)?['check_resolutions'] as List? ?? const []).whereType<Map>())
        if (r['original_status'] == 'failed' &&
            (((r['resolution'] as Map?)?['classification'] == 'corrected_and_verified' && (r['resolution'] as Map?)?['marked_by_owner'] != true) ||
                // An unchanged guard baseline the Bridge recognized itself (2026-11-25).
                ((r['resolution'] as Map?)?['classification'] == 'known_baseline' && (r['resolution'] as Map?)?['automatic'] == true)))
          {
            'event_id': r['event_id'],
            'covered_by': '${(r['resolution'] as Map)['event_id']}${(r['resolution'] as Map)['step'] == null ? '' : '/${(r['resolution'] as Map)['step']}'}',
            'basis': _clip('${(r['resolution'] as Map)['basis'] ?? ''}', 300),
            'why': (r['resolution'] as Map)['classification'] == 'known_baseline'
                ? 'unchanged baseline from ${(r['resolution'] as Map)['baseline_execution']}'
                : 'covered by the later passing check ${(r['resolution'] as Map)['event_id']}${(r['resolution'] as Map)['step'] == null ? '' : '/${(r['resolution'] as Map)['step']}'} of the same run',
          },
    ];
    final next = {
      ...e,
      'state': 'promoted',
      'proposal_id': proposalId,
      'plan_sha256': planSha,
      'history': [
        ...(e['history'] as List),
        if (cleared.isNotEmpty)
          {
            'at': at,
            'state': 'cleared_automatically',
            'execution_id': cont?.predecessor.id,
            'checks': cleared,
            'note': 'Cleared automatically: ${[for (final c in cleared) '${c['event_id']} (${c['why']})'].join('; ')}. Nothing in the evidence was changed.',
          },
        {'at': at, 'state': 'promoted', 'proposal_id': proposalId},
      ],
    };
    return [for (final x in entries) x['queue_id'] == queueId ? next : x];
  }

  Map<String, Object?>? _fulfillmentFacts(String project, Map<String, Object?> s, Map<String, Object?> e) {
    if (e['state'] != 'waiting') return null;
    final f = unlinkedFulfillment(project, s, e);
    if (f == null) return null;
    final facts = {'proposal_id': f.plan['proposal_id'], 'execution_id': f.executionId};
    return f.problem == null
        ? {
            'fulfilled_by': {
              ...facts,
              'link': 'unlinked_plan_exact_text',
              'basis': 'The launched plan was not proposed with this queue_id; the Bridge verified that its assignment is the request\'s exact text (sha256) and that ${f.executionId} ran that exact prompt${f.running ? ' (still running)' : ' and completed'}.',
            },
          }
        : {
            'fulfillment_unproven': {...facts, 'reason': f.problem},
          };
  }

  /// Why the next request waits for a correction of the last task, in plain words, or null when it does not (2026-11-24:
  /// "held means visible"). Two causes: the review itself asked for a correction, or the review accepted the work but the
  /// Bridge's verified evidence still shows a failed check that no later passing check of that run covers. It names each
  /// such check and the one action that clears it; raw evidence is never changed here.
  Map<String, Object?>? waitingForFix(String project) {
    final cont = control.continuation.evaluate(project);
    if (cont == null || !cont.reviewed || cont.successor != null || cont.kind != 'correction') return null;
    final e = cont.predecessor;
    final accepted = cont.review['status'] == 'reviewed' && cont.review['acceptance_met'] == true;
    final blockers = [
      for (final b in ((cont.recordOfPredecessor['verification'] as Map?)?['blockers'] as List? ?? const []).whereType<Map>())
        if (b['classification'] == 'active_unresolved')
          {
            'event_id': b['evidence_id'],
            'step': ?b['step'],
            'what': '${b['category'] ?? 'check'} failed: ${b['reason'] ?? 'no later passing check covers it'}',
            'command': ?b['check'],
            'later_passing_check': ?b['later_passing_check'],
            // What the owner compares before clearing (2026-11-25): both commands, and whether the Bridge confirmed that the
            // later check ran on the failing files ("confirmed") or could not tell ("not_confirmed").
            'later_passing_command': ?b['later_passing_command'],
            'same_files': ?b['same_files'],
          },
    ];
    final markable = blockers.any((b) => b['later_passing_check'] != null);
    if (!accepted) {
      final note = '${cont.review['note'] ?? ''}'.trim();
      return {
        'cause': 'review_needs_correction',
        'execution_id': e.id,
        'reason': 'Waiting for a fix: the review of ${e.id} asked for a correction${note.isEmpty ? '' : ' ("${_clip(note, 200)}")'}.',
        'because': 'the review of ${e.id} asked for a correction${note.isEmpty ? '' : ' ("${_clip(note, 200)}")'}',
        'checks': blockers,
        'action': 'The correction run fixes it and re-runs the checks; the reviewer starts it (propose_next_assignment with continuation_kind correction). This request starts by itself after the correction is accepted.',
        'who': 'reviewer',
      };
    }
    final names = [for (final b in blockers) b['event_id']].join(', ');
    return {
      'cause': 'unresolved_failed_check',
      'execution_id': e.id,
      'reason': 'Waiting for a fix: the review accepted ${e.id}, but the Bridge still sees ${blockers.length} failed check${blockers.length == 1 ? '' : 's'}'
          '${names.isEmpty ? '' : ' ($names)'} that no later passing check of that run covers.',
      'because': '${blockers.length == 1 ? 'one check' : '${blockers.length} checks'} of the accepted run ${e.id} failed'
          '${names.isEmpty ? '' : ' ($names)'} and no later passing check of that run on the same files covers '
          '${blockers.length == 1 ? 'it' : 'them'}',
      'checks': blockers,
      'action': markable
          ? 'If the later check named below ran on the same files, press "Clear this: the later check passed" (Monitor > What '
                'happens next, or Requests): the Bridge records who and when and changes nothing in the raw evidence, and the '
                'request starts. Otherwise a correction run must fix it and re-run the check as one plain command; the reviewer starts it.'
          : 'No later check of the same kind passed on those files in that run, so only a fix clears it: a correction run fixes it '
                'and re-runs the check as one plain command (the reviewer starts it: propose_next_assignment with continuation_kind correction).',
      'button': markable ? 'Clear this: the later check passed' : null,
      'who': markable ? 'owner' : 'reviewer',
    };
  }

  /// What the Monitor and the reviewer see: the running task separately, the waiting requests in
  /// order, planned and started ones, the recently cancelled that can still be undone, and the first
  /// request the reviewer may propose now (with its complete text).
  Map<String, Object?> view(String project) {
    final s = control.read(project);
    final entries = _entries(s);
    final now = _utc();
    int byPosition(Map<String, Object?> a, Map<String, Object?> b) => (a['position'] as int).compareTo(b['position'] as int);
    final states = {for (final e in entries) '${e['queue_id']}': effective(project, s, e)};
    final waiting = entries.where((e) => states[e['queue_id']] == 'waiting').toList()..sort(byPosition);
    final active = control.manager.activeFor(project);
    final blocked = waiting.isEmpty ? null : _notEligible(project, s);
    final auto = waiting.isEmpty ? null : autoStart(project, s);
    final fix = waiting.isEmpty || control.manager.activeFor(project) != null ? null : waitingForFix(project);
    // A running request whose execution cannot start is listed as `held` with the same run_status object the other
    // tools carry, never as `running` (2026-11-24). Display only: the stored record is unchanged.
    final activeRun = active == null ? null : runStatusOf(active, control.manager.config.project(project));
    final held = activeRun?['state'] == 'held';
    for (final k in states.keys.toList()) {
      if (held && states[k] == 'running') states[k] = 'held';
    }
    Map<String, Object?> row(Map<String, Object?> e, String status) => {
      'queue_id': e['queue_id'],
      'request_id': e['request_id'],
      'title': e['title'],
      'text': e['text'],
      'status': status,
      'position': e['position'],
      'added_at': e['added_at'],
      'version': versionOf(e),
      'proposal_sha256': e['proposal_sha256'],
      'history': e['history'],
      'restore_until': e['restore_until'],
      'proposal_id': e['proposal_id'],
      'link_verified': e['proposal_id'] == null ? null : linkVerified(s, e),
      ...?_fulfillmentFacts(project, s, e),
      ...?_closedDisplay(project, s, e, status),
      if (status == 'held' && activeRun != null) ...{
        'held_reason': activeRun['held_reason'],
        'run_status': activeRun,
      },
    };
    final first = waiting.isEmpty ? null : waiting.first;
    return {
      'running': active == null
          ? null
          : {
              'execution_id': active.id,
              'title': active.objective ?? 'Running task',
              'state': held ? 'held' : active.lifecycle,
              if (held) 'held_reason': activeRun!['held_reason'],
              'run_status': activeRun,
            },
      'waiting': [
        for (final (i, e) in waiting.indexed)
          row(
            e,
            i > 0
                ? 'waiting_in_line'
                : active != null
                ? (held ? 'waiting_for_held_run' : 'waiting_for_running_task')
                : fix != null
                ? 'waiting_for_fix'
                : auto != null
                ? (auto.eligible ? 'starting_automatically' : auto.owner ? 'waiting_for_owner' : 'waiting_for_review')
                : blocked == null
                ? 'needs_reviewer_proposal'
                : 'waiting_for_review',
          )..addAll({
            if (i == 0 && active == null && fix != null) ...{
              'waiting_reason': '${fix['reason']} ${fix['action']}',
              // The plain sentence the Monitor's main card leads with (2026-11-25).
              'fix': {...fix, 'title': e['title'], 'owner_line': 'Your request "${e['title']}" is waiting because ${fix['because']}.'},
            }
            else if (i == 0 && active == null && auto?.reason != null) 'waiting_reason': auto!.reason,
          }),
      ],
      'planned': [
        for (final e in entries)
          if (states[e['queue_id']] == 'planned') row(e, 'planned'),
      ],
      'undoable': [
        for (final e in entries)
          if (e['state'] == 'cancelled' &&
              DateTime.tryParse('${e['restore_until']}') != null &&
              now.isBefore(DateTime.parse('${e['restore_until']}')))
            row(e, 'cancelled'),
      ],
      'started': [
        for (final e in entries)
          if (states[e['queue_id']] == 'running' || states[e['queue_id']] == 'held' || states[e['queue_id']] == 'started')
            row(e, '${states[e['queue_id']]}'),
      ],
      // Carried out by a launched plan that did not name them, with the proven link (see unlinkedFulfillment).
      'fulfilled': [
        for (final e in entries)
          if (states[e['queue_id']] == 'fulfilled') row(e, 'fulfilled'),
      ],
      // Waiting requests a launched plan may have carried out, whose link the Bridge could not prove: they stay in line
      // and are reported here on their own, never marked fulfilled.
      'unproven_fulfillments': [
        for (final e in waiting)
          if (unlinkedFulfillment(project, s, e)?.problem != null) row(e, 'waiting'),
      ],
      // For the reviewer: the first request that may be proposed now, exactly as saved. Propose it
      // with propose_next_assignment and its queue_id; the owner does not retype it.
      'next_for_reviewer': first == null
          ? null
          : {
              'eligible': blocked == null && auto?.eligible != true,
              'reason': blocked ?? (auto?.eligible == true ? 'It starts automatically: the Bridge launches it with its saved text.' : null),
              'starts_automatically': ?auto?.eligible,
              'waiting_reason': fix == null ? auto?.reason : '${fix['reason']} ${fix['action']}',
              'waiting_for_fix': ?fix,
              'queue_id': first['queue_id'],
              'title': first['title'],
              'text': first['text'],
              'request_sha256': first['proposal_sha256'],
              'added_by': first['added_by'],
              'fulfillment_unproven': ?_fulfillmentFacts(project, s, first)?['fulfillment_unproven'],
              'how_to':
                  'Call propose_next_assignment with this queue_id, follows_execution_id of the latest reviewed '
                  'execution, an objective and acceptance_criteria. The request text is used exactly as saved.',
            },
      'undo_minutes': undoWindow.inMinutes,
    };
  }

  /// A started request whose run has finished is shown as "Closed (carried out)": display only, the record is kept.
  Map<String, Object?>? _closedDisplay(String project, Map<String, Object?> s, Map<String, Object?> e, String status) {
    if (status != 'started' && status != 'fulfilled') return null;
    return {'display_status': 'closed_carried_out', 'display_label': 'Closed (carried out)'};
  }

  static String _clip(String text, int n) => text.length <= n ? text : '${text.substring(0, n)}…';

  /// The default listing for tools: counts, the running item, every waiting request with its title, the first 300
  /// characters and the sha256 of its full text (and the version to act on it), planned requests, the next request
  /// for the reviewer, and the last [recent] closed requests by title. Full texts only with `full` (see [view]).
  Map<String, Object?> compactView(String project, {int recent = 5}) {
    final v = view(project);
    List<Map> rows(String key) => [for (final r in (v[key] as List)) r as Map];
    Map<String, Object?> brief(Map r) => {
      'queue_id': r['queue_id'],
      'title': r['title'],
      'status': r['status'],
      'position': r['position'],
      'version': r['version'],
      'text_preview': _clip('${r['text']}', 300),
      'text_chars': '${r['text']}'.length,
      'text_sha256': sha256.convert(utf8.encode('${r['text']}')).toString(),
      'waiting_reason': ?r['waiting_reason'],
      'fix': ?r['fix'],
      'held_reason': ?r['held_reason'],
      'added_at': r['added_at'],
    };
    final closed = [...rows('started').where((r) => r['status'] == 'started'), ...rows('fulfilled')]
      ..sort((a, b) => '${b['added_at']}'.compareTo('${a['added_at']}'));
    final next = v['next_for_reviewer'] as Map?;
    return {
      'compact': true,
      'counts': {
        'waiting': rows('waiting').length,
        'planned': rows('planned').length,
        'running': rows('started').where((r) => r['status'] == 'running').length,
        'held': rows('started').where((r) => r['status'] == 'held').length,
        'closed_carried_out': closed.length,
        'cancelled_undoable': rows('undoable').length,
      },
      'running': v['running'],
      'waiting': [for (final r in rows('waiting')) brief(r)],
      'planned': [for (final r in rows('planned')) brief(r)],
      'undoable': [for (final r in rows('undoable')) {'queue_id': r['queue_id'], 'title': r['title'], 'version': r['version'], 'restore_until': r['restore_until']}],
      'recently_closed': [
        for (final r in closed.take(recent)) {'queue_id': r['queue_id'], 'title': r['title'], 'status': 'closed_carried_out', 'label': 'Closed (carried out)'},
      ],
      'next_for_reviewer': next == null ? null : {...next, 'text': _clip('${next['text']}', 300), 'text_sha256': sha256.convert(utf8.encode('${next['text']}')).toString()},
      'unproven_fulfillments': [for (final r in rows('unproven_fulfillments')) {'queue_id': r['queue_id'], 'title': r['title']}],
      'undo_minutes': v['undo_minutes'],
      'full_text': 'Call with full=true for every request\'s complete text and history.',
    };
  }
}
