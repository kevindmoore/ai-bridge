import 'package:flutter/material.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import 'common.dart';
import 'request_actions.dart';

/// The owner's queued request held for a fix of the last task, at the top of "What happens next" (2026-11-25): one plain
/// sentence ("Your request … is waiting because …"), each failing check with the later check that passed, and, when the
/// Bridge offers it, one large button "Clear this: the later check passed" with a line saying exactly what it records. The
/// Requests panel keeps its own button.
class HeldRequestPanel extends StatelessWidget {
  const HeldRequestPanel({super.key, required this.c, required this.row});
  final MonitorController c;
  final Json row;

  static String sameFilesLine(Json check) => switch (text(check['same_files'])) {
    'confirmed' => 'Both ran on the same files.',
    _ => 'The Bridge could not confirm that both ran on the same files; compare the two commands above.',
  };

  Future<void> _clear(BuildContext context, Json fix, Json check) async {
    final project = c.selected.peek() ?? '';
    final eventId = text(check['event_id']), executionId = text(fix['execution_id']);
    final later = text(check['later_passing_check']);
    final done = await confirmAction(
      context,
      c,
      title: 'Clear this: the later check passed?',
      explanation:
          'Record that the failed check $eventId of $executionId is covered by the later check $later that passed in the same run. '
          '${sameFilesLine(check)} Your name and the time are recorded; nothing in the evidence or the review is changed. '
          'The request then starts by itself if nothing else holds it.',
      button: 'Clear this',
      busyLabel: 'Recording…',
      details: [
        'Failed: ${text(check['what'])}',
        if (text(check['command']).isNotEmpty) 'Failed command: ${text(check['command'])}',
        if (text(check['later_passing_command']).isNotEmpty) 'Later passing command: ${text(check['later_passing_command'])}',
      ].join('\n'),
      action: () => RequestActions(c).send(project, 'mark_check_covered', {
        'execution_id': executionId,
        'event_id': eventId,
        if (text(check['step']).isNotEmpty) 'step': text(check['step']),
        'proposal_version': text(row['version']),
        'confirmation': 'mark_check_covered $project $eventId',
      }, RequestActions.newOperationId()),
    );
    if (done == null || !context.mounted) return;
    // The card updates at once; the Bridge starts the request through its usual gates.
    await c.refresh();
    if (!context.mounted) return;
    ScaffoldMessenger.maybeOf(context)?.showSnackBar(
      SnackBar(content: Text('Cleared $eventId: covered by ${text(object(done['covered_by'])['event_id'], later)}. The request starts by itself if nothing else holds it.')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final fix = object(row['fix']);
    final checks = objects(fix['checks']);
    final line = text(fix['owner_line'], 'Your request "${text(row['title'])}" is waiting: ${text(fix['reason'])}');
    final locked = !c.canDecide || !c.connected.value;
    return Container(
      key: const Key('held-request'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: const Color(0xff3a2a10),
        border: Border.all(color: const Color(0xffffb74d), width: 2),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            line,
            key: const Key('held-request-line'),
            style: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700, height: 1.35, color: Colors.white),
          ),
          const SizedBox(height: 10),
          for (final check in checks) ...[
            Text(
              'Failed: ${text(check['event_id'])}${text(check['step']).isEmpty ? '' : '/${text(check['step'])}'} — ${text(check['what'])}',
              style: const TextStyle(fontSize: 15, color: Colors.white, height: 1.4),
            ),
            if (text(check['later_passing_check']).isNotEmpty)
              Text(
                'Passed later in the same run: ${text(check['later_passing_check'])}'
                '${text(check['later_passing_command']).isEmpty ? '' : ' (${text(check['later_passing_command'])})'}',
                style: const TextStyle(fontSize: 15, color: Colors.white, height: 1.4),
              ),
            if (text(fix['button']).isNotEmpty && text(check['later_passing_check']).isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12, bottom: 4),
                child: LayoutBuilder(
                  builder: (context, box) => Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(
                        width: box.maxWidth < 600 ? double.infinity : null,
                        child: FilledButton.icon(
                          key: Key('clear-held-${text(check['event_id'])}'),
                          style: FilledButton.styleFrom(
                            backgroundColor: const Color(0xffffb74d),
                            foregroundColor: Colors.black,
                            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 18),
                            textStyle: const TextStyle(fontSize: 18, fontWeight: FontWeight.w700),
                          ),
                          onPressed: locked ? null : () => _clear(context, fix, check),
                          icon: const Icon(Icons.check_circle_outline, size: 24),
                          label: const Text('Clear this: the later check passed'),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        '${text(check['event_id'])} failed; ${text(check['later_passing_check'])} passed later in the same run. '
                        '${sameFilesLine(check)} Nothing in the evidence is changed.',
                        key: Key('clear-held-note-${text(check['event_id'])}'),
                        style: const TextStyle(fontSize: 15, color: Colors.white, height: 1.4),
                      ),
                    ],
                  ),
                ),
              ),
            const SizedBox(height: 8),
          ],
          // Who acts next, by name (2026-11-25). When only the reviewer can clear it, the owner is told so and is not asked.
          Text(
            text(fix['who']) == 'reviewer'
                ? 'Who acts: ChatGPT, the independent reviewer. Only the reviewer can clear this, with a correction run; nothing is needed from you. The Bridge publishes this hold to the reviewer as a work.blocked event.'
                : 'Who acts: you. Press the button above if the later check ran on the same files; otherwise the reviewer starts a correction run.',
            key: const Key('held-request-who'),
            style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: Colors.white, height: 1.4),
          ),
          const SizedBox(height: 4),
          Text(text(fix['action']), style: const TextStyle(fontSize: 14, color: Color(0xffe0e0e0), height: 1.4)),
        ],
      ),
    );
  }
}
