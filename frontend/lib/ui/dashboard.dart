import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/presentation.dart';
import 'common.dart';
import 'details.dart';
import 'evidence_reconciliation.dart';
import 'overview.dart';
import 'owner_actions.dart';
import 'requests.dart';

class Dashboard extends StatelessWidget {
  const Dashboard({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => pageBody('dashboard', [
    const SizedBox(height: 8),
    TaskSummaryCard(c: c),
    ResultCard(c: c),
    NextCard(c: c),
    RequestsCard(c: c),
    SignalBuilder(
      builder: (context) {
        final closed = c.closedDecisions.value;
        if (closed.isEmpty) return const SizedBox.shrink();
        return ExpansionTile(
          key: const PageStorageKey('closed-decisions'),
          title: Text('Recently decided (${closed.length})'),
          maintainState: true,
          children: [
            for (final d in closed)
              ListTile(
                key: ValueKey('closed-${d.id}'),
                title: Text(d.title),
                subtitle: Text(
                  '${text(d.recordedOutcome['label'], text(d.raw['state_label'], 'Decided'))}${text(d.recordedOutcome['at']).isEmpty ? '' : ' · ${text(d.recordedOutcome['at'])}'}',
                ),
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => DecisionPage(c: c, decision: d),
                  ),
                ),
              ),
          ],
        );
      },
    ),
  ]);
}

class HistoryPage extends StatelessWidget {
  const HistoryPage({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final p = c.project;
      return pageBody('history-${p?.id}', [
        section('History', [
          if (p?.executions.isEmpty ?? true)
            paragraph('No executions recorded.'),
          for (final e in p?.executions ?? <Execution>[])
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(e.title),
              subtitle: Text(
                '${historyStatus(e, p!, c.automation.value)}${e.finishedAt == null ? '' : ' · ${e.finishedAt}'}',
              ),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => openExecution(context, c, p.id, e.id),
            ),
        ]),
      ]);
    },
  );
}

String recordedState(dynamic value) =>
    const {
      'queued': 'Queued; process not started',
      'running': 'Running',
      'finalizing': 'Collecting final evidence',
      'completed': 'Verified',
      'in_progress': 'In progress',
      'pending': 'Pending',
      'awaiting_verification': 'Awaiting verification',
      'review_pending': 'Awaiting independent review',
      'not_accepted': 'Not independently verified',
      'failed': 'Failed',
      'blocked': 'Blocked',
      'unavailable': 'Evidence unavailable',
      'done': 'Done',
      'missing': 'Missing',
      'none': 'None',
      'waiting': 'Waiting',
      'uncertain': 'Uncertain',
      'not_needed': 'Not needed',
      'mac_only': 'This Mac only',
      'accepted': 'Accepted',
      'correction': 'Correction requested',
      'not_met': 'Acceptance not met',
      'launched': 'Launched',
      'authorized': 'Authority permits a successor; none proposed or running',
      'ready': 'Proposed and authorized, ready',
      'owner_recovery_required': 'Cancelled — awaiting owner decision',
      'owner_judgment': 'Awaiting owner decision',
      'blocked_protected': 'Blocked: protected operation',
      'unverified': 'Not confirmed',
      'unconfirmed': 'Delivery unconfirmed',
      'delivered': 'Delivered',
      'superseded': 'Historical, not sent',
      'owner_approval_required': 'Owner approval required',
      'active': 'Active',
      'expired': 'Expired',
    }[value] ??
    text(value, 'Unknown');
List<Widget> workEvidence(Json summary) {
  final a = object(summary['activity']),
      g = object(summary['engineering']),
      evaluation = object(g['evaluation']),
      last = object(g['last_event']),
      next = object(g['next']),
      completed = object(g['last_completed']);
  return [
    if (a.isNotEmpty) ...[
      metadata('Current activity', text(a['title'], 'No activity recorded')),
      if (text(a['category']).isNotEmpty)
        metadata('Activity category', text(a['category'])),
      if (text(a['target']).isNotEmpty)
        metadata('Command or target', text(a['target'])),
      if (text(a['agent']).isNotEmpty)
        metadata('Working subagent', text(a['agent'])),
      if (text(a['since']).isNotEmpty)
        metadata('Activity since', text(a['since'])),
      if (a['long_running'] == true) paragraph('Long-running command'),
      if (a['also_running'] is num && a['also_running'] > 0)
        metadata('Other tool calls running', '${a['also_running']}'),
      if (text(a['note']).isNotEmpty) paragraph(text(a['note'])),
    ],
    if (objects(summary['subagents']).isNotEmpty)
      ExpansionTile(
        key: const PageStorageKey('running-subagents'),
        title: const Text('Subagents'),
        children: [
          for (final agent in objects(summary['subagents']))
            ListTile(
              title: Text(text(agent['description'], text(agent['id']))),
              subtitle: Text(
                [
                  recordedState(agent['status']),
                  text(agent['last_activity']),
                  text(agent['summary']),
                  text(agent['note']),
                ].where((s) => s.isNotEmpty).join(' · '),
              ),
            ),
        ],
      ),
    ...evidenceReconciliation(
      object(object(object(summary['progress'])['tests'])['reconciliation']),
    ),
    if (g.isNotEmpty) ...[
      if (text(g['source']).isNotEmpty)
        metadata('Milestone source', text(g['source'])),
      if (object(g['counts']).isNotEmpty)
        metadata(
          'Step states',
          object(g['counts']).entries
              .map((e) => '${e.value} ${recordedState(e.key)}')
              .join(' · '),
        ),
      metadata(
        'Current milestone',
        text(g['current_phase'], 'No milestone in progress') +
            (g['current_basis'] == 'order'
                ? ' (next in the assignment; no evidence for it yet)'
                : ''),
      ),
      if (last.isNotEmpty)
        metadata(
          'Latest engineering event',
          '${text(last['kind'])}: ${text(last['target'])}${text(last['at']).isEmpty ? '' : ' · ${last['at']}'}',
        ),
      if (completed.isNotEmpty)
        metadata(
          'Last verified milestone',
          '${text(completed['title'])}${text(completed['at']).isEmpty ? '' : ' · ${completed['at']}'}',
        ),
      if (next.isNotEmpty)
        metadata(
          'Next milestone',
          '${text(next['title'])} · ${recordedState(next['state'])}',
        ),
      if (g['remaining_criteria'] is List)
        metadata(
          'Criteria awaiting independent acceptance',
          (g['remaining_criteria'] as List).isEmpty
              ? 'None'
              : (g['remaining_criteria'] as List).join(' · '),
        ),
      if (evaluation.isNotEmpty) ...[
        metadata(
          'Evaluation progress',
          evaluation['available'] == true
              ? '${evaluation['completed']} / ${evaluation['total']} completed'
              : text(evaluation['reason'], 'Evidence unavailable'),
        ),
        if (evaluation['available'] == true) ...[
          for (final entry in object(evaluation['groups']).entries)
            metadata(entry.key, '${entry.value}'),
          if (text(evaluation['group_by']).isNotEmpty)
            metadata('Grouped by', text(evaluation['group_by'])),
          if (text(evaluation['basis']).isNotEmpty)
            paragraph(text(evaluation['basis'])),
        ],
      ],
      for (final m in objects(g['milestones']))
        ExpansionTile(
          key: PageStorageKey('milestone-${m['id']}'),
          title: Text(
            '${text(m['title'])} · ${recordedState(m['state'])}${m['reopened'] == true ? ' (reopened)' : ''}',
          ),
          children: [
            paragraph(text(m['detail'], 'No evidence recorded.')),
            if (text(m['at']).isNotEmpty)
              metadata('Recorded at', text(m['at'])),
          ],
        ),
      if (text(g['note']).isNotEmpty) paragraph(text(g['note'])),
    ],
  ];
}

List<Widget> deliveryEvidence(Json delivery, {Json postReview = const {}}) {
  final waiting = postReview['state'] == 'waiting_for_owner';
  final stages = objects(delivery['stages'])
      .map(
        (s) => waiting && s['id'] == 'next'
            ? {...s, 'state': 'owner_judgment', 'detail': postReview['reason']}
            : s,
      )
      .toList();
  final review = stages.where((s) => s['id'] == 'review').firstOrNull,
      delivered = stages.where((s) => s['id'] == 'delivered').firstOrNull;
  final received =
      text(review?['state']).isNotEmpty && review?['state'] != 'pending'
      ? 'An independent review is recorded; notification delivery is separate.'
      : delivered?['state'] == 'done'
      ? 'The completion message is confirmed in the ChatGPT conversation.'
      : 'Receipt of the completion message is not confirmed.';
  return [
    paragraph(received),
    _deliveryGuide(),
    if (waiting || text(delivery['blocker']).isNotEmpty)
      metadata(
        'Blocker',
        waiting ? text(postReview['reason']) : text(delivery['blocker']),
      ),
    for (final stage in stages)
      Padding(
        key: ValueKey(stage['id']),
        padding: const EdgeInsets.only(bottom: 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${stage['id'] == 'owner' ? 'Local macOS notification request' : text(stage['label'], text(stage['id']))} · ${recordedState(stage['state'])}',
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
            if (text(stage['at']).isNotEmpty)
              metadata('Recorded at', text(stage['at'])),
            if (text(stage['detail']).isNotEmpty)
              paragraph(
                stage['id'] == 'owner'
                    ? stage['state'] == 'mac_only'
                          ? 'A local notification request was recorded. Receipt by you and platform push delivery are not confirmed.'
                          : 'No local notification request is recorded. Platform push delivery is unknown.'
                    : text(stage['detail']),
              ),
          ],
        ),
      ),
    if (text(delivery['note']).isNotEmpty) paragraph(text(delivery['note'])),
  ];
}

/// The four separately recorded things the delivery chronology can show; none proves another.
Widget _deliveryGuide() => Column(
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    paragraph('Four things are recorded separately, and none proves another:'),
    for (final line in const [
      'Event delivery: ChatGPT’s endpoint received the completion event. This is receipt only.',
      'Completed review: ChatGPT recorded an independent verdict on the work.',
      'Recorded report: ChatGPT stated that it posted a report. It does not confirm you were notified.',
      'Push delivery is unknown: the Bridge cannot verify that your device was notified.',
    ])
      Padding(
        padding: const EdgeInsets.only(left: 12, bottom: 6),
        child: Text('• $line', style: const TextStyle(height: 1.5)),
      ),
    const SizedBox(height: 10),
  ],
);
