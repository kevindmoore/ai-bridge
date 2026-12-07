/// What the project is actually doing after the owner's decision was saved.
///
/// A saved decision and the work that depends on it are separate facts. This
/// maps the continuation reconciler's read-only assessment to one owner-facing
/// state and never claims work started unless an execution is running:
///
/// - `running`: Claude Code is working;
/// - `queued`: a published, authorized plan is ready to launch;
/// - `waiting_for_owner`: another owner decision or approval is open;
/// - `blocked`: another gate refuses the next step, named in `blocked_by`;
/// - `idle`: nothing is pending (no executions, goal completed, experiment closed).
///
/// `work_started` is true only for `running`. The assessment is recomputed on
/// every read (no timers, nothing stored), so a reload or another client
/// always sees the current truth, never the answer at the time of the click.
Map<String, Object?> decisionAftermath(
  Map<String, Object?> assessment, {
  Map? decision,
}) {
  final state = '${assessment['state']}';
  final post = assessment['post_review'] as Map?;
  final reason = '${assessment['reason'] ?? post?['reason'] ?? ''}';
  final blockedBy = '${assessment['blocked_by'] ?? post?['blocked_by'] ?? ''}';

  final (String kind, String label, String by) = switch (state) {
    'running' => ('running', 'Work is running', ''),
    'ready' => (
      'queued',
      assessment['launch_now'] == true
          ? 'The next step is queued and the Bridge will launch it'
          : 'The next step is registered and waits to be launched',
      '',
    ),
    'awaiting_review_disposition' => (
      'blocked',
      'Saved. No work has started: the review still needs an independent disposition',
      'review_disposition',
    ),
    'awaiting_review' => (
      'blocked',
      'Saved. No work has started: the execution has no recorded review yet',
      'review',
    ),
    'waiting_for_owner' => (
      'waiting_for_owner',
      'Saved. No work has started: another owner decision or approval is open',
      blockedBy,
    ),
    'awaiting_next_action' when post?['owner_decision_answered'] == true => (
      'blocked',
      'Saved. Waiting for ChatGPT: it must now save a correction proposal, which still needs its own exact approval. ChatGPT does not act on Bridge events by itself, so ask it to continue. No assignment is approved and no work has started.',
      'no_proposal',
    ),
    'awaiting_next_action' => (
      'blocked',
      'Saved. Waiting for ChatGPT to propose the next step. ChatGPT does not act on Bridge events by itself, so ask it to continue. No work has started.',
      'no_proposal',
    ),
    'paused' || 'stopped' => (
      'blocked',
      'Saved. No work has started: automation is $state',
      'owner_control',
    ),
    'manual' => (
      'blocked',
      'Saved. No work has started: the next assignment needs your confirmation',
      'manual_authority',
    ),
    'blocked' => (
      'blocked',
      'Saved. No work has started: another gate refuses the next step',
      blockedBy,
    ),
    'no_executions' ||
    'goal_completed' ||
    'experiment_completed' => ('idle', 'Saved. Nothing further is pending', ''),
    _ => ('blocked', 'Saved. No work has started', state),
  };
  // Only ChatGPT can move the work on (it writes the next assignment), and it
  // does not act on the events it receives: say so, since when the wait
  // began, and give the owner the exact words to send it.
  final waitingForChatGpt = by == 'no_proposal';
  final project = '${decision?['project'] ?? assessment['project'] ?? ''}';
  final decided = (decision?['resolution'] as Map?)?['at'] as String?;
  final reviewed = post?['review_at'] as String?;
  final since = [?decided, ?reviewed]..sort();
  final option = (decision?['selection'] as Map?)?['option_id'];
  return {
    'state': kind,
    if (waitingForChatGpt) ...{
      'waiting_for': 'chatgpt',
      'waiting_since': ?since.lastOrNull,
      'chatgpt_prompt': [
        'Continue $project.',
        if (decision != null)
          'I ${option == null ? 'answered' : 'chose option $option on'} decision ${decision['id']}.',
        'Call get_pending_handoff for $project, then ${post?['owner_decision_answered'] == true ? 'save the correction proposal' : 'propose the next assignment'} with propose_next_assignment${assessment['predecessor'] == null ? '' : ' (follows ${assessment['predecessor']})'}.',
      ].join(' '),
    },
    'label': label,
    'reason': reason,
    'blocked_by': by.isEmpty ? null : by,
    'work_started': kind == 'running',
    'next_actor': post?['next_actor'] ?? (state == 'awaiting_next_action' ? 'reviewer' : null),
    'assessment': state,
    'predecessor': assessment['predecessor'],
    'successor': assessment['successor'],
    'active_execution': assessment['active_execution'],
    'checked_at': DateTime.now().toUtc().toIso8601String(),
  };
}
