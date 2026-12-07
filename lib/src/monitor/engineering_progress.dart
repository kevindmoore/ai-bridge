import 'milestone_evidence.dart';

export 'milestone_evidence.dart' show EvidenceContext, PartState;

/// Milestone states. `review_pending`: no Bridge check exists for the step,
/// so only the independent ChatGPT review can confirm it; `not_accepted`:
/// that review did not accept the assignment. `awaiting_verification`: the
/// work is reported done and its Bridge evidence is still being collected.
/// `unavailable`: an expected verification record is missing.
const milestoneStates = [
  'completed',
  'in_progress',
  'pending',
  'awaiting_verification',
  'review_pending',
  'not_accepted',
  'failed',
  'blocked',
  'unavailable',
];

/// Progress against the engineering assignment itself: the milestones
/// registered for the execution (or derived from its prompt), each judged
/// only by its declared bridge evidence and re-derived on every read, so a
/// bridge restart or a replayed stream yields the same states and never a
/// duplicate milestone. A later verified failure reopens a completed check
/// milestone. Progress is completed milestones over the total, never
/// elapsed time, tool calls or tokens.
Map<String, Object?> engineeringProgress({
  required List<Map<String, Object?>> milestones,
  required String source,
  required EvidenceContext cx,
  required List<Map<String, Object?>> criteria,
}) {
  final out = [
    for (final ms in milestones)
      _judge(ms, [
        for (final p in (ms['evidence'] as List? ?? const []).whereType<Map>())
          judgePart(p, cx),
      ], cx.ended),
  ];
  int count(String s) => out.where((x) => x['state'] == s).length;
  final completed = out.where((x) => x['state'] == 'completed').toList()
    ..sort((a, b) => '${a['at'] ?? ''}'.compareTo('${b['at'] ?? ''}'));
  final current = out.where((x) => x['state'] == 'in_progress').firstOrNull;
  // The engineering work in assignment order: the review step comes next
  // only once nothing before it is still pending.
  bool open(Map x) =>
      x['state'] == 'pending' || x['state'] == 'awaiting_verification';
  bool isReview(Map x) => x['kind'] == 'review';
  // While running with no milestone-specific evidence yet, the first open
  // step in assignment order is the current one (said so in its basis).
  final work = out.where((x) => !isReview(x) && open(x)).toList();
  final byOrder = current == null && !cx.ended ? work.firstOrNull : null;
  final upcoming = work.where((x) => x != byOrder);
  final next =
      out
          .where((x) => x['state'] == 'failed' || x['state'] == 'blocked')
          .firstOrNull ??
      upcoming.firstOrNull ??
      (work.isEmpty && current == null
          ? out.where((x) => isReview(x) && open(x)).firstOrNull
          : null);
  final remaining = [
    for (final c in criteria)
      if ((c['review'] as Map?)?['state'] != 'accepted') c['label'],
  ];
  final last = cx.m.lastTool;
  return {
    'source': source,
    'milestones': out,
    'completed': count('completed'),
    'failed': count('failed'),
    'blocked': count('blocked'),
    'unavailable': count('unavailable'),
    'counts': {for (final s in milestoneStates) s: count(s)},
    'total': out.length,
    'current_phase': (current ?? byOrder)?['title'],
    'current_basis': current != null
        ? 'evidence'
        : byOrder != null
        ? 'order'
        : null,
    'last_event': last == null
        ? null
        : {'kind': last.cat, 'target': last.target, 'at': last.ts},
    'last_completed': completed.lastOrNull == null
        ? null
        : {
            'id': completed.last['id'],
            'title': completed.last['title'],
            'at': completed.last['at'],
          },
    'next': next == null
        ? null
        : {'id': next['id'], 'title': next['title'], 'state': next['state']},
    'evaluation': out
        .map((x) => x['counter'])
        .whereType<Map<String, Object?>>()
        .firstOrNull,
    'remaining_criteria': remaining,
    'note':
        'Milestone completion counts milestones verified by the Bridge or '
        'accepted by the independent review; it is not an estimate of the '
        'work remaining.',
  };
}

/// One milestone from its evidence parts, worst first: a verified failure
/// or a blocker, then work in progress, a missing record, evidence still
/// being collected, nothing started, and last the steps only the review
/// can confirm. Completed needs every part completed.
Map<String, Object?> _judge(
  Map<String, Object?> ms,
  List<PartState> parts,
  bool ended,
) {
  final checked = parts.where((p) => p.verifiable).toList();
  final states = parts.map((p) => p.state).toSet();
  final anyDone = states.contains('completed');
  final state = states.contains('failed')
      ? 'failed'
      : states.contains('blocked')
      ? 'blocked'
      : states.every((s) => s == 'completed')
      ? 'completed'
      : states.contains('in_progress') ||
            (!ended && anyDone && states.contains('pending'))
      ? 'in_progress'
      : states.contains('unavailable')
      ? 'unavailable'
      : states.contains('awaiting_verification')
      ? 'awaiting_verification'
      : states.contains('pending')
      ? 'pending'
      : states.contains('not_accepted')
      ? 'not_accepted'
      : 'review_pending';
  final ats = checked.map((p) => p.at).whereType<String>().toList()..sort();
  final kinds = (ms['evidence'] as List? ?? const []).whereType<Map>().map(
    (p) => p['kind'],
  );
  return {
    'id': ms['id'],
    'title': ms['title'],
    'state': state,
    if (kinds.contains('review')) 'kind': 'review',
    'verifiable': checked.isNotEmpty,
    'detail': parts.map((p) => p.detail).join(' · '),
    if (state == 'completed' && ats.isNotEmpty) 'at': ats.last,
    if (checked.any((p) => p.reopened)) 'reopened': true,
    'counter': ?parts.map((p) => p.counter).whereType<Map>().firstOrNull,
  };
}
