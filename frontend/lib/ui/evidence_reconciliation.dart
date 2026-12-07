import 'package:flutter/material.dart';

import '../data/models.dart';
import 'common.dart';

/// The execution's test evidence, classified by the Bridge (the same reading the connector gives): current failures, verified
/// baseline failures, corrected failures and unknown checks, shown separately, beside the independent review. When the review
/// and the evidence disagree the reason and next action are stated in plain words; neither is collapsed into the other.
List<Widget> evidenceReconciliation(Json r) {
  if (r.isEmpty) return const [];
  final counts = object(r['counts']), review = object(r['review']);
  final disagreement = object(r['disagreement']);
  Widget group(String key, String title, String empty) {
    final rows = objects(r[key]);
    final n = (counts[key] as num?)?.toInt() ?? rows.length;
    return ExpansionTile(
      key: PageStorageKey('evidence-$key'),
      title: Text('$title ($n)', key: Key('evidence-title-$key')),
      subtitle: n == 0 ? Text(empty) : null,
      initiallyExpanded: key == 'current_failures' && rows.isNotEmpty,
      children: [
        for (final row in rows)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '${text(row['event_id'])}${text(row['step']).isEmpty ? '' : ' · ${text(row['step'])}'}${text(row['resolved_by']).isEmpty ? '' : ' · covered by ${text(row['resolved_by'])}'}',
                  style: const TextStyle(fontWeight: FontWeight.w600),
                ),
                if (text(row['command']).isNotEmpty) Text(text(row['command'])),
                if (text(row['title']).isNotEmpty)
                  Text('${text(row['category'])}: ${text(row['title'])}'),
                if (text(row['basis']).isNotEmpty) Text(text(row['basis'])),
                if (text(row['note']).isNotEmpty) Text(text(row['note'])),
                if (text(row['missing_identity']).isNotEmpty)
                  Text(
                    'Identity not proven: ${text(row['missing_identity'])}',
                    key: const Key('evidence-missing-identity'),
                  ),
                if (text(row['unverified_baseline_claim']).isNotEmpty)
                  Text(
                    'Unverified baseline claim: ${text(row['unverified_baseline_claim'])}',
                    key: const Key('evidence-unverified-claim'),
                  ),
                if (text(row['next_action']).isNotEmpty)
                  Text('Next: ${text(row['next_action'])}'),
              ],
            ),
          ),
      ],
    );
  }

  return [
    const Divider(),
    const Text(
      'Test evidence and independent review',
      style: TextStyle(fontWeight: FontWeight.w700),
    ),
    paragraph(text(r['headline'])),
    metadata(
      'Independent review',
      '${text(review['label'])}${text(review['at']).isEmpty ? '' : ' · ${review['at']}'}',
    ),
    group(
      'current_failures',
      'Current failures',
      'None: every failure is covered or verified.',
    ),
    group(
      'baseline_failures',
      'Verified baseline failures',
      'None verified against retained baseline evidence.',
    ),
    group('corrected_failures', 'Corrected failures', 'None.'),
    group('unknown_checks', 'Unknown checks', 'None.'),
    group('other_errors', 'Other unresolved errors (not checks)', 'None.'),
    metadata('Passed checks', '${counts['passed_checks'] ?? 0}'),
    if (disagreement.isNotEmpty) ...[
      const Text(
        'The review and the evidence disagree',
        key: Key('evidence-disagreement'),
        style: TextStyle(fontWeight: FontWeight.w700),
      ),
      paragraph(text(disagreement['summary'])),
      paragraph('Next action: ${text(disagreement['next_action'])}'),
    ] else
      paragraph('The review and the evidence agree.'),
    paragraph(text(r['how_to_read'])),
  ];
}

/// Where an execution's evidence follow-ups stand (the Bridge's `evidence_followup` reading): the evidence items still
/// open, each with the exact reason the latest attempt did not close it, every verification attempt with its state
/// (planned, queued, running, finished), and who acts next.
List<Widget> evidenceFollowup(Json f) {
  if (f.isEmpty) return const [];
  final open = objects(f['open_items']), closed = objects(f['closed_items']);
  final next = object(f['next']);
  const actors = {
    'chatgpt': 'ChatGPT',
    'owner': 'The owner',
    'claude': 'Claude Code',
    'bridge': 'The Bridge',
  };
  String attempt(Json a) {
    final items = a['items'] is List
        ? (a['items'] as List).join(', ')
        : text(a['items']);
    final run = text(a['execution_id']);
    return [
      'Attempt ${a['attempt'] ?? '?'}',
      if (text(a['followup_id']).isNotEmpty) text(a['followup_id']),
      text(a['status']),
      if (run.isNotEmpty) run,
      if (items.isNotEmpty) items,
    ].join(' · ');
  }

  return [
    const Divider(),
    Text(
      'Evidence follow-up for ${text(f['original_execution_id'])}',
      key: const Key('evidence-followup'),
      style: const TextStyle(fontWeight: FontWeight.w700),
    ),
    paragraph(
      open.isEmpty
          ? 'No evidence item is open.'
          : '${open.length} evidence item${open.length == 1 ? '' : 's'} still open${closed.isEmpty ? '' : ', ${closed.length} closed by a verified re-run'}.',
    ),
    for (final item in open)
      Padding(
        key: Key('evidence-followup-open-${text(item['item'])}'),
        padding: const EdgeInsets.only(bottom: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${text(item['item'])} · open',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            for (final r in (item['reasons'] as List? ?? const []))
              Text('$r', style: const TextStyle(height: 1.45)),
          ],
        ),
      ),
    for (final item in closed)
      Text(
        '${text(item['item'])} · closed by ${text(item['resolved_by'])}',
        key: Key('evidence-followup-closed-${text(item['item'])}'),
      ),
    for (final a in objects(f['attempts'])) ...[
      Text(attempt(a), key: Key('evidence-followup-attempt-${a['attempt']}-${text(a['followup_id'])}')),
      if (text(a['launch_blocked_because']).isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(left: 12, bottom: 6),
          child: Text(
            'Cannot start${text(a['launch_blocked_at']).isEmpty ? '' : ' (checked ${text(a['launch_blocked_at'])})'}: ${text(a['launch_blocked_because'])}',
            key: Key('evidence-followup-blocker-${text(a['followup_id'])}'),
            style: const TextStyle(height: 1.45),
          ),
        ),
    ],
    const SizedBox(height: 8),
    Text(
      next['actor'] == null
          ? 'Next: ${text(next['action'])}'
          : 'Next: ${actors[next['actor']] ?? text(next['actor'])} · ${text(next['action'])}',
      key: const Key('evidence-followup-next'),
      style: const TextStyle(fontWeight: FontWeight.w600, height: 1.5),
    ),
  ];
}
