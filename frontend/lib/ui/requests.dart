import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/bridge_api.dart';
import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/overview_model.dart';
import 'common.dart';
import 'details.dart';
import 'overview.dart';
import 'request_actions.dart';

/// The owner's requests for the selected project: the task in progress shown separately, then every
/// waiting request in order, each with a readable title, status, View details and Cancel request.
/// Cancelling asks first (naming the request), acts on exactly that request, and offers Undo. It never
/// stops the running task, never touches another request, and never approves or launches anything
/// itself. Move up / Move down change only the order of waiting requests. In a simple-governance
/// project the Bridge starts the next request by itself after an accepted review (queuing it was the
/// owner's approval); a request that needs the owner says why. Otherwise a waiting request becomes a
/// proposal through the reviewer, under the normal review and approval rules.
class RequestsCard extends StatelessWidget {
  const RequestsCard({super.key, required this.c});
  final MonitorController c;

  static String statusLabel(String status) => switch (status) {
    'waiting_for_running_task' => 'Next — waits for the task in progress',
    'waiting_for_review' => 'Next — waits for the review of the last task',
    'needs_reviewer_proposal' =>
      'Next — the reviewer can turn it into a proposal now',
    'starting_automatically' => 'Next — starts automatically',
    'waiting_for_owner' => 'Next — waits for you',
    'waiting_for_fix' => 'Waiting for a fix',
    'planned' =>
      'Planned — a proposal exists and follows its normal approval rules',
    'running' => 'In progress',
    'held' => 'Held — waits for you',
    'waiting_for_held_run' => 'Next — waits for the held run',
    'started' => 'Started',
    'fulfilled' => 'Carried out',
    'closed_carried_out' => 'Closed (carried out)',
    _ => 'Waiting in line',
  };

  /// Moves one waiting request up or down. Only the order changes; nothing starts and nothing is approved.
  Future<void> _move(BuildContext context, Json row, String direction) async {
    final project = c.selected.peek() ?? '';
    final title = text(row['title']), id = text(row['queue_id']), version = text(row['version']);
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      await _actions.sendRetained(project, 'queue_move', {
        'queue_id': id,
        'proposal_version': version,
        'direction': direction,
        'confirmation': 'queue_move $project $id',
      }, 'move|$project|$id|$version|$direction');
      messenger?.showSnackBar(
        SnackBar(content: Text('Moved “$title” ${direction == 'up' ? 'up' : 'down'} in the waiting list.')),
      );
    } on BridgeFailure catch (e) {
      messenger?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 15),
          content: Text(
            e.uncertain
                ? 'The move may not have been saved: ${e.message} Refresh to see the saved order.'
                : 'Not moved: ${e.message}',
          ),
        ),
      );
    }
  }

  RequestActions get _actions => RequestActions(c);

  /// "Mark as covered by the later passing check": the owner's own judgment, recorded with who and when. The Bridge picks
  /// the later passing check of the same kind in the same run itself and changes nothing in the raw evidence.
  Future<void> _markCovered(BuildContext context, Json row, Json fix, Json check) async {
    final project = c.selected.peek() ?? '';
    final eventId = text(check['event_id']), executionId = text(fix['execution_id']);
    final done = await confirmAction(
      context,
      c,
      title: 'Mark as covered by the later passing check?',
      explanation:
          'Record that the failed check $eventId of $executionId is covered by a later check of the same kind that passed in the same run. '
          'The Bridge finds that check itself and refuses if there is none. Your name and the time are recorded; the raw evidence and the review do not change.',
      button: 'Mark as covered',
      busyLabel: 'Recording…',
      details: text(check['what']),
      action: () => _actions.send(project, 'mark_check_covered', {
        'execution_id': executionId,
        'event_id': eventId,
        if (text(check['step']).isNotEmpty) 'step': text(check['step']),
        'proposal_version': text(row['version']),
        'confirmation': 'mark_check_covered $project $eventId',
      }, RequestActions.newOperationId()),
    );
    if (done == null || !context.mounted) return;
    final by = object(done['covered_by']);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('Marked $eventId as covered by ${text(by['event_id'])}. The request starts by itself if nothing else blocks it.')),
    );
  }


  Future<void> _cancel(BuildContext context, Json row) async {
    // Captured now: what happens later is for THIS project and THIS request, whatever is selected next.
    final project = c.selected.peek() ?? '';
    final title = text(row['title']),
        id = text(row['queue_id']),
        version = text(row['version']);
    final operationId = RequestActions.newOperationId();
    final done = await confirmAction(
      context,
      c,
      title: 'Cancel this request?',
      explanation:
          'Cancel “$title”? It leaves the waiting list. The task in progress and your other requests are not affected. You can undo for 10 minutes.',
      button: 'Cancel request',
      busyLabel: 'Cancelling…',
      details:
          'Request $id, version $version. Cancelling is recorded; nothing is deleted.',
      action: () => _actions.sendReconciled(project, 'queue_cancel', {
        'queue_id': id,
        'proposal_version': version,
        'confirmation': 'queue_cancel $project $id',
      }, operationId),
    );
    if (done == null || !context.mounted) return;
    final cancelled = object(done['request']);
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(
        key: const Key('request-cancelled-snackbar'),
        duration: const Duration(seconds: 10),
        content: Text('Cancelled “$title”. Undo is available for 10 minutes.'),
        action: SnackBarAction(
          label: 'Undo',
          onPressed: () => _undo(
            ScaffoldMessenger.maybeOf(context),
            project,
            cancelled,
            title,
          ),
        ),
      ),
    );
  }

  /// Undo keeps one operation id for this exact request and version until it is confirmed, so every
  /// Retry is recognized by the Bridge and checked against the saved state first: it records once.
  Future<void> _undo(
    ScaffoldMessengerState? messenger,
    String project,
    Json row,
    String title,
  ) async {
    final id = text(row['queue_id']), version = text(row['version']);
    try {
      await _actions.sendRetained(project, 'queue_restore', {
        'queue_id': id,
        'proposal_version': version,
        'confirmation': 'queue_restore $project $id',
      }, 'restore|$project|$id|$version');
      messenger?.showSnackBar(
        SnackBar(
          content: Text('Restored “$title” to its place in the waiting list.'),
        ),
      );
    } on BridgeFailure catch (e) {
      messenger?.showSnackBar(
        SnackBar(
          duration: const Duration(seconds: 15),
          content: Text(
            e.uncertain
                ? 'Undo may not have been saved: ${e.message} Press Retry: the saved list is checked first, and “$title” is restored only once.'
                : 'Not restored: ${e.message} Press Retry to try again.',
          ),
          action: SnackBarAction(
            label: 'Retry',
            onPressed: () => _undo(messenger, project, row, title),
          ),
        ),
      );
    }
  }

  Future<void> _add(BuildContext context) async {
    final project = c.selected.peek() ?? '';
    final messenger = ScaffoldMessenger.maybeOf(context);
    final result = await Navigator.of(context).push<Json>(
      MaterialPageRoute(
        builder: (_) => AddRequestPage(c: c, project: project),
      ),
    );
    if (result == null) return;
    final title = text(object(result['request'])['title']);
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          result['reconciled'] == true
              ? 'Added “$title”. The answer was lost, but the saved state confirms it was recorded.'
              : 'Added “$title” to the waiting list. It starts only after the task in progress is reviewed.',
        ),
      ),
    );
  }

  void _details(BuildContext context, Json row) => openPage(
    context,
    'Request',
    pageBody('request-${text(row['queue_id'])}', [
      Text(
        text(row['title']),
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 8),
      StatusChip(statusLabel(text(row['status'])), Tone.info),
      const SizedBox(height: 12),
      paragraph(text(row['text'])),
      paragraph(switch (text(row['status'])) {
        'needs_reviewer_proposal' => 'Next step: the reviewer turns this request into a proposal. You do not need to type it again; the proposal follows the normal review and approval rules.',
        'starting_automatically' => 'It starts by itself with the text you saved: you approved it by adding it to the list.',
        'waiting_for_owner' => text(row['waiting_reason']).isEmpty ? 'It waits for you before it starts.' : text(row['waiting_reason']),
        'waiting_for_fix' => text(row['waiting_reason']),
        'planned' => 'A proposal was made from this request. Whether it needs your approval is shown with the proposal. To cancel the request, withdraw the planned proposal first.',
        'held' => 'Accepted but not started. ${text(row['held_reason'])} ${text(object(row['run_status'])['next_action'])}'.trim(),
        'running' || 'started' => 'This request has started. Use the task controls to follow or stop it.',
        'fulfilled' => 'This request was carried out by ${text(object(row['fulfilled_by'])['execution_id'])}. ${text(object(row['fulfilled_by'])['basis'])}',
        _ => 'It waits its turn. Nothing starts from this list.',
      }),
      ExpansionTile(
        key: const PageStorageKey('request-technical-details'),
        title: const Text('Technical details'),
        children: [
          metadata('Request', text(row['queue_id'])),
          metadata('Version', text(row['version'])),
          metadata('Request hash', text(row['proposal_sha256'])),
          metadata('Added', text(row['added_at'])),
          if (text(row['proposal_id']).isNotEmpty)
            metadata('Proposal', text(row['proposal_id'])),
        ],
      ),
    ]),
  );

  Widget _row(
    BuildContext context,
    Json row, {
    required bool canCancel,
    required bool locked,
    bool canMoveUp = false,
    bool canMoveDown = false,
  }) => Container(
    key: Key('request-row-${text(row['queue_id'])}'),
    margin: const EdgeInsets.only(bottom: 10),
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      border: Border.all(color: const Color(0xff3b4852)),
      borderRadius: BorderRadius.circular(8),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          text(row['title']),
          style: const TextStyle(fontWeight: FontWeight.w600, height: 1.4),
        ),
        const SizedBox(height: 6),
        StatusChip(statusLabel(text(row['status'])), Tone.neutral),
        if (text(row['waiting_reason']).isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              text(row['waiting_reason']),
              key: Key('request-reason-${text(row['queue_id'])}'),
              style: const TextStyle(height: 1.4),
            ),
          ),
        if (text(row['status']) == 'waiting_for_fix')
          for (final check in objects(object(row['fix'])['checks']))
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '${text(check['event_id'])}: ${text(check['what'])}'
                    '${text(check['later_passing_check']).isEmpty ? '' : ' Later passing check of the same kind: ${text(check['later_passing_check'])}.'}',
                    key: Key('request-fix-check-${text(check['event_id'])}'),
                    style: const TextStyle(height: 1.4),
                  ),
                  if (text(object(row['fix'])['button']).isNotEmpty && text(check['later_passing_check']).isNotEmpty)
                    OutlinedButton(
                      key: Key('mark-covered-${text(check['event_id'])}'),
                      onPressed: locked ? null : () => _markCovered(context, row, object(row['fix']), check),
                      child: Text(text(object(row['fix'])['button'])),
                    ),
                ],
              ),
            ),
        if (object(row['fulfillment_unproven']).isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              'Possibly carried out by ${text(object(row['fulfillment_unproven'])['execution_id'])}, but the Bridge could not '
              'prove the link, so it stays in line: ${text(object(row['fulfillment_unproven'])['reason'])}',
              key: Key('request-unproven-${text(row['queue_id'])}'),
              style: const TextStyle(height: 1.4),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 6,
          children: [
            OutlinedButton(
              key: Key('details-${text(row['queue_id'])}'),
              onPressed: () => _details(context, row),
              child: const Text('View details'),
            ),
            if (canCancel)
              OutlinedButton(
                key: Key('cancel-${text(row['queue_id'])}'),
                onPressed: locked ? null : () => _cancel(context, row),
                child: const Text('Cancel request'),
              ),
            if (canMoveUp)
              TextButton(
                key: Key('move-up-${text(row['queue_id'])}'),
                onPressed: locked ? null : () => _move(context, row, 'up'),
                child: const Text('Move up'),
              ),
            if (canMoveDown)
              TextButton(
                key: Key('move-down-${text(row['queue_id'])}'),
                onPressed: locked ? null : () => _move(context, row, 'down'),
                child: const Text('Move down'),
              ),
          ],
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final automation = c.automation.value;
      if (automation == null) return const SizedBox.shrink();
      final queue = object(automation.raw['request_queue']);
      final running = object(queue['running']);
      final waiting = objects(queue['waiting']);
      final planned = objects(queue['planned']);
      final undoable = objects(queue['undoable']);
      // Carried out: proven unlinked fulfilments, and started requests whose run has finished (shown as closed).
      final fulfilled = [
        ...objects(queue['fulfilled']),
        for (final r in objects(queue['started']))
          if (text(r['display_status']) == 'closed_carried_out') r,
      ];
      final locked = c.busy.value || c.unreconciled.value.isNotEmpty;
      final add = TextButton(
        key: const Key('request-add'),
        onPressed: locked ? null : () => _add(context),
        child: const Text('Add request'),
      );
      // The run started from a request is already the current task in the summary; it is repeated here only when it
      // is not the project's active run.
      final elsewhere = running.isNotEmpty && text(running['execution_id']) != c.project?.active?.id;
      final history = fulfilled.isEmpty
          ? null
          : ExpansionTile(
              key: const PageStorageKey('requests-carried-out'),
              tilePadding: EdgeInsets.zero,
              dense: true,
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              title: Text('Carried out (${fulfilled.length})'),
              children: [
                for (final row in fulfilled)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 4),
                    child: Wrap(
                      spacing: 8,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          text(object(row['fulfilled_by'])['execution_id']).isEmpty
                              ? '${text(row['title'])} — ${statusLabel('closed_carried_out')}'
                              : '${text(row['title'])} — by ${text(object(row['fulfilled_by'])['execution_id'])}',
                          key: Key('request-fulfilled-${text(row['queue_id'])}'),
                        ),
                        TextButton(
                          key: Key('details-${text(row['queue_id'])}'),
                          onPressed: () => _details(context, row),
                          child: const Text('View details'),
                        ),
                        // What the Bridge cleared by itself before this request started (2026-11-25), with the time.
                        for (final h in objects(row['history']).where((h) => h['state'] == 'cleared_automatically'))
                          Text(
                            '${text(h['at']).length >= 16 ? text(h['at']).substring(0, 16).replaceFirst('T', ' ') : text(h['at'])} UTC · ${text(h['note'])}',
                            key: Key('request-cleared-${text(row['queue_id'])}'),
                            style: const TextStyle(color: Color(0xffa7b5c0)),
                          ),
                      ],
                    ),
                  ),
              ],
            );
      if (waiting.isEmpty && planned.isEmpty && undoable.isEmpty && !elsewhere) {
        // An empty queue is one line; carried-out history stays one tap away.
        return card(
          key: const Key('requests'),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                key: const Key('requests-empty'),
                spacing: 12,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  const Text(
                    'Requests',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Color(0xffa7b5c0)),
                  ),
                  const Text('None waiting', style: TextStyle(color: Color(0xffa7b5c0))),
                  add,
                ],
              ),
              ?history,
            ],
          ),
        );
      }
      return card(
        key: const Key('requests'),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            cardTitle('Requests', trailing: add),
            if (elsewhere) ...[
              const Text(
                'In progress now',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 6,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      text(running['title']),
                      key: const Key('running-request'),
                      style: const TextStyle(height: 1.4),
                    ),
                    const StatusChip('In progress', Tone.good),
                    TextButton(
                      key: const Key('open-running-task'),
                      onPressed: () => openExecution(
                        context,
                        c,
                        c.selected.peek() ?? '',
                        text(running['execution_id']),
                      ),
                      child: const Text('Open running task'),
                    ),
                  ],
                ),
              ),
            ],
            if (planned.isNotEmpty) ...[
              const Text(
                'Planned from the queue',
                style: TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
              for (final row in planned)
                _row(context, row, canCancel: false, locked: locked),
            ],
            if (waiting.isNotEmpty) ...[
              Text(
                'Waiting (${waiting.length})',
                style: const TextStyle(fontWeight: FontWeight.w700),
              ),
              const SizedBox(height: 6),
            ],
            for (final (i, row) in waiting.indexed)
              _row(
                context,
                row,
                canCancel: true,
                locked: locked,
                canMoveUp: i > 0,
                canMoveDown: i < waiting.length - 1,
              ),
            for (final row in undoable)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Wrap(
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Cancelled: ${text(row['title'])}',
                      key: Key('cancelled-${text(row['queue_id'])}'),
                    ),
                    TextButton(
                      key: Key('undo-${text(row['queue_id'])}'),
                      onPressed: locked
                          ? null
                          : () => _undo(
                              ScaffoldMessenger.maybeOf(context),
                              c.selected.peek() ?? '',
                              row,
                              text(row['title']),
                            ),
                      child: const Text('Undo'),
                    ),
                  ],
                ),
              ),
            ?history,
          ],
        ),
      );
    },
  );
}
