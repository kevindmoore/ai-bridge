import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/overview_model.dart';
import '../state/presentation.dart';
import 'waiting_for_chatgpt.dart';
import 'common.dart';
import 'details.dart';
import 'evidence_reconciliation.dart';
import 'header_extras.dart';
import 'held_request.dart';
import 'markdown.dart';
import 'owner_actions.dart';

const _muted = Color(0xffa7b5c0);

Color toneColor(Tone t) => switch (t) {
  Tone.good => const Color(0xff7ddc9a),
  Tone.warn => const Color(0xffe8c06a),
  Tone.bad => const Color(0xffff9a9a),
  Tone.info => const Color(0xff8cc8f2),
  Tone.neutral => const Color(0xffc3ced6),
};
IconData toneIcon(Tone t) => switch (t) {
  Tone.good => Icons.check_circle_outline,
  Tone.warn => Icons.error_outline,
  Tone.bad => Icons.cancel_outlined,
  Tone.info => Icons.autorenew,
  Tone.neutral => Icons.schedule,
};

// A Material (not a DecoratedBox) so ListTile and ExpansionTile ink paints inside the card.
Widget card(Widget child, {Key? key}) => Container(
  key: key,
  width: double.infinity,
  margin: const EdgeInsets.only(bottom: 16),
  child: Material(
    color: const Color(0xff182127),
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: const BorderSide(color: Color(0xff34414b)),
    ),
    child: Padding(padding: const EdgeInsets.all(20), child: child),
  ),
);
Widget cardTitle(String title, {Widget? trailing}) => Padding(
  padding: const EdgeInsets.only(bottom: 12),
  child: Wrap(
    spacing: 12,
    runSpacing: 8,
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      Text(
        title,
        style: const TextStyle(
          fontSize: 15,
          fontWeight: FontWeight.w600,
          color: _muted,
          letterSpacing: .2,
        ),
      ),
      ?trailing,
    ],
  ),
);

/// Status is always a label and an icon as well as a colour.
class StatusChip extends StatelessWidget {
  const StatusChip(this.label, this.tone, {super.key, this.icon});
  final String label;
  final Tone tone;
  final IconData? icon;
  @override
  Widget build(BuildContext context) {
    final color = toneColor(tone);
    return Semantics(
      label: 'Status: $label',
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: color.withValues(alpha: .55)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon ?? toneIcon(tone), size: 16, color: color),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                label,
                style: TextStyle(
                  fontWeight: FontWeight.w700,
                  fontSize: 13,
                  color: color,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Rebuilds only its own subtree every second, so live timing never rebuilds the screen or moves the scroll position.
class Tick extends StatefulWidget {
  const Tick({super.key, required this.builder});
  final Widget Function(BuildContext) builder;
  @override
  State<Tick> createState() => _TickState();
}

class _TickState extends State<Tick> {
  late final Timer clock;
  @override
  void initState() {
    super.initState();
    clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    clock.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.builder(context);
}

Widget metric(Key key, String label, Widget value, {String? note}) => Column(
  key: key,
  crossAxisAlignment: CrossAxisAlignment.start,
  children: [
    Text(
      label,
      style: const TextStyle(
        fontSize: 13,
        color: _muted,
        fontWeight: FontWeight.w500,
      ),
    ),
    const SizedBox(height: 4),
    value,
    if (note != null)
      Padding(
        padding: const EdgeInsets.only(top: 2),
        child: Text(
          note,
          style: const TextStyle(fontSize: 13, color: _muted, height: 1.4),
        ),
      ),
  ],
);
Text metricValue(String value, {Color? color}) => Text(
  value,
  style: TextStyle(
    fontSize: 17,
    fontWeight: FontWeight.w700,
    height: 1.3,
    color: color,
  ),
);

/// Four columns on desktop, two on tablets, stacked on narrow phones.
Widget metricGrid(List<Widget> items) => LayoutBuilder(
  builder: (context, box) {
    final cols = box.maxWidth >= 860
        ? 4
        : box.maxWidth >= 460
        ? 2
        : 1;
    const gap = 20.0;
    final w = (box.maxWidth - gap * (cols - 1)) / cols;
    return Wrap(
      spacing: gap,
      runSpacing: 16,
      children: [for (final i in items) SizedBox(width: w, child: i)],
    );
  },
);

class TaskSummaryCard extends StatelessWidget {
  const TaskSummaryCard({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final p = c.project,
          o = c.overview.value,
          a = c.automation.value,
          r = c.review.value;
      final s = taskSummary(p, c.progress.value, r);
      final next = nextStep(p, a, r, c.decisions.value, readFailure: c.readFailure.value);
      // "Disconnected" is a background warning: only after 10 continuous seconds.
      final connected = c.connected.value || !c.connectionWarning.warn.value;
      final now = currentState(
        p,
        a,
        r,
        c.decisions.value,
        next,
        connected: connected,
        readFailure: c.readFailure.value,
        // A decision and a separate technical failure are two problems; approval alone is not the status.
        bridgeLabel: next.ownerDecision.isNotEmpty && next.technical.isNotEmpty
            ? 'Decision needed; separate technical blocker'
            : projectStatus(p, a, r, connected),
      );
      final active = p?.active, e = s.execution;
      final writable = c.connected.value && !c.busy.value;
      final development = p?.autonomous == true
          ? p?.automation == 'enabled'
                ? 'Autonomous within the approved scope'
                : 'Autonomous authority saved; automation is ${p?.automation}.'
          : 'Manual';
      // A run's review is shown once its execution has finished; while it runs there is no review to show.
      final reviewShown = s.kind != RunKind.running && s.kind != RunKind.queued;
      final request = object(object(a?.raw['request_queue'])['running']);
      final undelivered = undeliveredCompletion(p);
      return card(
        key: const Key('task-summary'),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  p?.name ?? 'Your projects',
                  style: const TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w700,
                    color: _muted,
                  ),
                ),
                StatusChip(now.headline, now.tone, key: const Key('current-state'), icon: Icons.flag_outlined),
              ],
            ),
            if (p != null) ...[
              const SizedBox(height: 10),
              ProjectChips(project: p, automationState: a?.project == p.id ? a!.state : null),
            ],
            const SizedBox(height: 12),
            // An undelivered completion is something to act on, never "nothing needed".
            if (undelivered != null && !now.ownerMustAct)
              _undeliveredLine(undelivered)
            else
              _ownerLine(now),
            if (now.command.isNotEmpty) _commandLine(context, now.command),
            const SizedBox(height: 8),
            Text(now.detail, key: const Key('current-detail'), style: const TextStyle(color: _muted, height: 1.5)),
            if (now.correcting)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Wrap(
                  key: const Key('previous-run-link'),
                  spacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Corrects the previous run: ${now.previous == null ? now.previousId : shortTitle(now.previous!.title, max: 90)}',
                      style: const TextStyle(height: 1.5),
                    ),
                    TextButton(
                      onPressed: () => openExecution(context, c, p!.id, now.previousId, tab: 'Review'),
                      child: const Text('View previous run'),
                    ),
                  ],
                ),
              ),
            if (text(request['title']).isNotEmpty && text(request['execution_id']) == active?.id)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Started from your request: ${text(request['title'])}',
                  key: const Key('running-request'),
                  style: const TextStyle(color: _muted, height: 1.5),
                ),
              ),
            const SizedBox(height: 18),
            Text(
              s.kind == RunKind.none ? s.title : '${s.kind == RunKind.latest ? 'Last run' : s.heading}: ${s.title}',
              key: const Key('task-title'),
              style: const TextStyle(
                fontSize: 20,
                fontWeight: FontWeight.w700,
                height: 1.35,
              ),
            ),
            if (s.kind == RunKind.latest)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  'Run ${s.status.toLowerCase()}',
                  key: const Key('last-run-status'),
                  style: TextStyle(color: toneColor(s.tone)),
                ),
              ),
            const SizedBox(height: 16),
            metricGrid([
              metric(
                const Key('metric-started'),
                'Started',
                metricValue(
                  s.started == null
                      ? (s.kind == RunKind.queued
                            ? 'Not started'
                            : 'Not recorded')
                      : formatLocal(s.started!),
                ),
              ),
              metric(
                const Key('metric-elapsed'),
                s.durationLabel,
                s.live && s.started != null
                    ? Tick(
                        builder: (_) => metricValue(
                          formatDuration(DateTime.now().difference(s.started!)),
                        ),
                      )
                    : metricValue(
                        s.duration == null ? '—' : formatDuration(s.duration!),
                      ),
              ),
              metric(
                const Key('metric-activity'),
                'Latest activity',
                _activity(s),
              ),
              if (reviewShown)
                metric(
                  const Key('metric-review'),
                  'Review',
                  Row(
                    children: [
                      Icon(
                        toneIcon(s.reviewTone),
                        size: 18,
                        color: toneColor(s.reviewTone),
                      ),
                      const SizedBox(width: 6),
                      Flexible(
                        child: metricValue(
                          s.review == 'Pending' ? 'Awaiting independent review' : s.review,
                          color: toneColor(s.reviewTone),
                        ),
                      ),
                    ],
                  ),
                ),
            ]),
            if (s.step != null && s.kind != RunKind.latest)
              Padding(
                padding: const EdgeInsets.only(top: 16),
                child: Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(
                        text: 'Current step: ',
                        style: TextStyle(color: _muted),
                      ),
                      TextSpan(
                        text: s.step,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                    ],
                  ),
                  key: const Key('current-step'),
                ),
              ),
            if (s.inactivity != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(
                  s.inactivity!,
                  style: const TextStyle(color: _muted, height: 1.5),
                ),
              ),
            if (s.kind == RunKind.running)
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text(
                  'Elapsed time shows how long the task has run, not how close it is to done.',
                  style: TextStyle(color: _muted, fontSize: 13),
                ),
              ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (e != null) ...[
                  TextButton(
                    onPressed: () => openExecution(context, c, p!.id, e.id),
                    child: const Text('View details'),
                  ),
                  if (active != null)
                    TextButton(
                      onPressed: () => openExecution(
                        context,
                        c,
                        p!.id,
                        active.id,
                        tab: 'Instructions',
                      ),
                      child: const Text('Read instructions'),
                    ),
                  if (active != null)
                    TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: toneColor(Tone.bad),
                      ),
                      onPressed: writable && o?.allowStop == true
                          ? () => confirmAction(
                              context,
                              c,
                              title: 'Stop this execution',
                              explanation:
                                  'Project: ${p!.name}\n${active.title}\n\nThis cancels exactly the active execution. It does not stop future automation. Cancelled work is not recovered automatically.',
                              button: 'Stop Execution',
                              action: () => c.mutate(
                                'executions/${Uri.encodeComponent(active.id)}/stop',
                                {'confirm': active.id, 'project': p.id},
                                'stop',
                                localOnly: false,
                              ),
                            )
                          : null,
                      child: const Text('Stop Execution'),
                    ),
                ] else
                  const Text(
                    'Use New Task to give Claude Code a complete assignment with an objective and acceptance criteria.',
                    style: TextStyle(color: _muted),
                  ),
              ],
            ),
            // Technical metadata: shown on request, and only what is actually recorded.
            ExpansionTile(
              key: PageStorageKey('task-technical-${e?.id ?? 'none'}'),
              tilePadding: EdgeInsets.zero,
              dense: true,
              title: const Text('Technical details', style: TextStyle(fontSize: 13.5, color: _muted)),
              expandedCrossAxisAlignment: CrossAxisAlignment.start,
              childrenPadding: const EdgeInsets.only(bottom: 4),
              children: [
                if (e != null) metadata('Execution', e.id),
                if (e != null && e.continuationKind.isNotEmpty)
                  metadata('Relationship', '${e.isCorrection ? 'Correction of' : 'Follows'} ${e.predecessorId}'),
                if (e != null && e.hasAgent) metadata('Agent', e.agentDisplayNameText),
                if (e != null && e.hasModel)
                  metadata(e.modelLabel, '${e.modelDisplay}${e.modelNote == null ? '' : ' (${e.modelNote})'}'),
                if (text(active?.raw['launch_authority']).isNotEmpty)
                  metadata('Launch authority', text(active!.raw['launch_authority'])),
                metadata('Development', development),
              ],
            ),
          ],
        ),
      );
    },
  );

  /// Whether the owner must act, on its own line, so it is never inferred from a colour or a chip.
  Widget _ownerLine(CurrentState now) {
    // Nothing owed by the owner is not the same as all is well: a blocked project is neutral, never green.
    final blocked = !now.ownerMustAct && (now.kind == CurrentKind.blocked || now.kind == CurrentKind.unread);
    final color = toneColor(now.ownerMustAct ? Tone.warn : blocked ? Tone.neutral : Tone.good);
    return Row(
      key: const Key('owner-action-line'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(
          now.ownerMustAct
              ? Icons.pan_tool_alt_outlined
              : blocked
              ? Icons.info_outline
              : Icons.check_circle_outline,
          size: 20,
          color: color,
        ),
        const SizedBox(width: 8),
        Expanded(
          child: Text(
            now.ownerLine,
            style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color, height: 1.3),
          ),
        ),
      ],
    );
  }

  /// The completion never reached ChatGPT: the owner's line says so, in warning colour, with the Bridge's own advice.
  Widget _undeliveredLine(({String title, String detail}) u) {
    final color = toneColor(Tone.warn);
    return Column(
      key: const Key('undelivered-warning'),
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(Icons.mark_email_unread_outlined, size: 20, color: color),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                u.title,
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: color, height: 1.3),
              ),
            ),
          ],
        ),
        Padding(
          padding: const EdgeInsets.only(left: 28, top: 4),
          child: Text(u.detail, style: const TextStyle(height: 1.5)),
        ),
      ],
    );
  }

  /// The one exact command that clears what holds the project, selectable and with a copy button.
  Widget _commandLine(BuildContext context, String command) => Padding(
    padding: const EdgeInsets.only(top: 8, left: 28),
    child: Wrap(
      key: const Key('owner-action-command'),
      spacing: 8,
      runSpacing: 4,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SelectableText(command, style: const TextStyle(fontFamily: 'monospace', height: 1.4)),
        OutlinedButton.icon(
          key: const Key('copy-owner-command'),
          onPressed: () {
            unawaited(Clipboard.setData(ClipboardData(text: command)));
            ScaffoldMessenger.maybeOf(context)?.showSnackBar(
              const SnackBar(content: Text('Command copied. Run it in Terminal; the held run then starts by itself.')),
            );
          },
          icon: const Icon(Icons.copy, size: 16),
          label: const Text('Copy command'),
        ),
      ],
    ),
  );

  Widget _activity(TaskSummary s) {
    if (s.kind == RunKind.queued) return metricValue('Not started yet');
    if (s.activity == null && s.activityAt == null) {
      return metricValue(
        s.kind == RunKind.latest
            ? 'No activity recorded'
            : 'No activity recorded yet',
      );
    }
    final label = s.kind == RunKind.latest && s.activity == null
        ? 'Finished'
        : s.activity!;
    final at = s.activityAt;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        metricValue(label),
        if (at != null)
          s.live
              ? Tick(
                  builder: (_) => Text(
                    '${formatAge(DateTime.now().difference(at))} · ${formatLocal(at)}',
                    style: const TextStyle(
                      fontSize: 13,
                      color: _muted,
                      height: 1.4,
                    ),
                  ),
                )
              : Text(
                  '${formatAge(DateTime.now().difference(at))} · ${formatLocal(at)}',
                  style: const TextStyle(
                    fontSize: 13,
                    color: _muted,
                    height: 1.4,
                  ),
                ),
      ],
    );
  }
}

Tone projectTone(Project? p, Automation? a, Review? r) {
  final t = projectStatus(p, a, r, true);
  if (t.startsWith('Blocked') ||
      t == 'Disconnected' ||
      t == 'Stopped' ||
      t == 'Cancelled') {
    return Tone.bad;
  }
  if (t.contains('approval') ||
      t.contains('decision needed') ||
      t == 'Paused') {
    return Tone.warn;
  }
  if (t == 'Completed') return Tone.good;
  if (t.contains('running') ||
      t.contains('Reviewing') ||
      t.contains('evidence')) {
    return Tone.info;
  }
  return Tone.neutral;
}

class NextCard extends StatelessWidget {
  const NextCard({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final p = c.project,
          a = c.automation.value,
          decisions = c.decisions.value;
      final n = nextStep(
        p,
        a,
        c.review.value,
        decisions,
        readFailure: c.readFailure.value,
        closed: c.closedDecisions.value,
        scopeCovered:
            object(c.scope.value?.raw['proposal_approval'])['scope_covered'] ==
            true,
        proposalNext: () {
          final next = object(
            object(c.scope.value?.raw['proposal_approval'])['next'],
          );
          return text(next['text']).isEmpty
              ? ''
              : 'Next: ${next['actor'] == 'owner' ? 'you' : text(next['actor'])}. ${text(next['text'])}';
        }(),
      );
      final proposal = n.assignment;
      // While a run is active the summary above already says what happens next; this card returns only when there is
      // something more to show (an open decision or a failed refresh).
      final running = {NextLifecycle.queued, NextLifecycle.running, NextLifecycle.finalizing}.contains(n.lifecycle);
      if (running && decisions.isEmpty && c.readFailure.value.isEmpty) {
        return const SizedBox.shrink();
      }
      return card(
        key: const Key('next-step'),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            cardTitle(
              'What happens next',
              // The summary above already states the current state; its label is not repeated here.
              trailing: n.label == currentState(p, a, c.review.value, decisions, n, bridgeLabel: projectStatus(p, a, c.review.value, true)).headline
                  ? null
                  : StatusChip(n.label, n.tone),
            ),
            // A held queued request leads the card (2026-11-25): the plain reason, the checks and the clearing button.
            if (heldRequest(a) case final held?) HeldRequestPanel(c: c, row: held),
            if (n.objective.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  n.objective,
                  style: const TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w700,
                    height: 1.35,
                  ),
                ),
              ),
            if (c.readFailure.value.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Wrap(
                  key: const Key('refresh-failure'),
                  spacing: 12,
                  runSpacing: 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      'Current state could not be refreshed: ${c.readFailure.value}',
                      style: TextStyle(color: toneColor(Tone.bad)),
                    ),
                    OutlinedButton(onPressed: c.refresh, child: const Text('Retry')),
                  ],
                ),
              ),
            paragraph(n.explanation),
            if (n.waitingForChatGpt)
              WaitingForChatGpt(
                key: ValueKey('waiting-${n.waitingSince}'),
                since: n.waitingSince,
                prompt: n.chatgptPrompt,
              ),
            if (n.ownerDecision.isNotEmpty)
              _issue(
                'Decision needed',
                Icons.how_to_vote_outlined,
                Tone.warn,
                n.ownerDecision,
              ),
            if (n.technical.isNotEmpty) ...[
              _issue(
                'Technical blocker',
                Icons.build_circle_outlined,
                Tone.bad,
                n.technical,
                note: n.ownerDecision.isNotEmpty
                    ? 'Your decision does not clear this blocker. It needs its own fix.'
                    : null,
              ),
              if (n.technicalDetail.isNotEmpty)
                ExpansionTile(
                  key: PageStorageKey(
                    'technical-blocker-${proposal?.id ?? 'none'}',
                  ),
                  tilePadding: EdgeInsets.zero,
                  title: const Text('Technical details'),
                  children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: paragraph(n.technicalDetail),
                    ),
                  ],
                ),
            ],
            if (proposal != null &&
                proposal.state == 'planned' &&
                n.action != NextAction.none) ...[
              if (objects(
                object(
                  c.scope.value?.raw['proposal_approval'],
                )['related_permissions'],
              ).any((g) => g['state'] == 'granted'))
                paragraph(
                  'Related operation permission is approved for its recorded decision. It does not automatically authorize this exact assignment.',
                ),
            ],
            ProposalApprovalButtons(c: c),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (proposal != null && n.action != NextAction.none)
                  // Secondary while Approve / Reject are offered right above it.
                  (proposalAwaitingApproval(c) == null
                      ? FilledButton.new
                      : FilledButton.tonal)(
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => ProposalDecisionPage(
                          c: c,
                          assignment: proposal,
                          project: p!.id,
                        ),
                      ),
                    ),
                    child: Text(switch (n.action) {
                      NextAction.viewApproved => 'View approved assignment',
                      _ => 'Review proposed assignment',
                    }),
                  ),
                for (final d in decisions)
                  FilledButton.tonal(
                    key: ValueKey('decide-${d.id}'),
                    onPressed: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => DecisionPage(c: c, decision: d),
                      ),
                    ),
                    child: Text(
                      decisions.length == 1
                          ? 'Review decision'
                          : 'Review decision: ${shortTitle(d.title, max: 40)}',
                    ),
                  ),
                if (decisions.isNotEmpty && p != null)
                  SignalBuilder(
                    builder: (context) => TextButton(
                      key: const ValueKey('close-all-decisions'),
                      onPressed: c.canDecide && c.connected.value
                          ? () => closeAllDecisions(context, c, p.id)
                          : null,
                      child: const Text('Close all open decisions'),
                    ),
                  ),
                if (proposal != null)
                  TextButton(
                    onPressed: () =>
                        showAssignment(context, c, proposal, p?.id ?? ''),
                    child: const Text('View proposed assignment'),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
  Widget _issue(
    String label,
    IconData icon,
    Tone tone,
    String body, {
    String? note,
  }) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 10),
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(
      color: toneColor(tone).withValues(alpha: .08),
      borderRadius: BorderRadius.circular(8),
      border: Border.all(color: toneColor(tone).withValues(alpha: .45)),
    ),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 18, color: toneColor(tone)),
            const SizedBox(width: 8),
            Text(
              label,
              style: TextStyle(
                fontWeight: FontWeight.w700,
                color: toneColor(tone),
              ),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Text(body, style: const TextStyle(height: 1.5)),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              note,
              style: const TextStyle(color: _muted, height: 1.5),
            ),
          ),
      ],
    ),
  );
}

class ResultCard extends StatelessWidget {
  const ResultCard({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final p = c.project,
          r = c.review.value,
          latest = p?.latestResult,
          progress = c.progress.value,
          summary = c.resultSummary.value;
      if (latest == null) {
        return card(
          key: const Key('latest-result'),
          Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              cardTitle('Latest result & review'),
              paragraph('No completed work is recorded yet.'),
            ],
          ),
        );
      }
      final facts = verificationFacts(progress, latest.id);
      final delivered =
          object(summary['execution'])['id'] == latest.id &&
              object(summary['delivery']).isNotEmpty
          ? deliveryStatus(
              object(summary['delivery']),
              postReview: currentPostReview(p, c.automation.value, r),
            )
          : null;
      final mine = r != null && r.executionId == latest.id;
      Widget part(String label, Widget body) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              label,
              style: const TextStyle(
                fontWeight: FontWeight.w700,
                color: _muted,
                fontSize: 13.5,
              ),
            ),
            const SizedBox(height: 4),
            body,
          ],
        ),
      );
      final active = p?.active;
      final verdict = reviewOf(latest, r);
      // The run a correction re-works keeps its verdict, evidence and history exactly as recorded, collapsed under the
      // correction. Its issues are being addressed, not resolved, until the correction's own review is recorded.
      final corrected = active != null && active.isCorrection && active.predecessorId == latest.id;
      final reworking = active == null && latest.isCorrection && verdict.label == 'Pending';
      final reworked = reworking ? p?.executions.where((e) => e.id == latest.predecessorId).firstOrNull : null;
      final content = <Widget>[
            if (active != null && !corrected)
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: const Text(
                  'This is the previous run. The run in progress is reviewed after it finishes.',
                  style: TextStyle(color: _muted),
                ),
              ),
            LayoutBuilder(
              builder: (context, box) {
                final two = box.maxWidth >= 860;
                final w = two ? (box.maxWidth - 32) / 2 : box.maxWidth;
                return Wrap(
                  spacing: 32,
                  children: [
                    SizedBox(
                      width: w,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          part(
                            'Task objective',
                            Text(
                              shortTitle(latest.title, max: 220),
                              style: const TextStyle(height: 1.55),
                            ),
                          ),
                          part(
                            'What changed and was verified',
                            Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  executionMeaning(latest),
                                  style: const TextStyle(height: 1.55),
                                ),
                                if (facts.isEmpty)
                                  Padding(
                                    padding: const EdgeInsets.only(top: 4),
                                    child: Text(
                                      p?.active != null
                                          ? 'Verification details for this earlier task are in its details.'
                                          : 'No structured verification summary was recorded. The retained report has the details.',
                                      style: const TextStyle(
                                        color: _muted,
                                        height: 1.5,
                                      ),
                                    ),
                                  )
                                else
                                  for (final f in facts)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 4),
                                      child: Text(
                                        f,
                                        style: const TextStyle(
                                          color: _muted,
                                          height: 1.5,
                                        ),
                                      ),
                                    ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                    SizedBox(
                      width: w,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          part(
                            'Independent review',
                            Text(
                              mine
                                  ? reviewSummary(r)
                                  : r == null
                                  ? 'Reading the independent review…'
                                  : 'Independent review is still pending.',
                              style: const TextStyle(height: 1.55),
                            ),
                          ),
                          part(
                            'What this means for the application',
                            Text(
                              mine ? resultMeaning(r) : 'An accepted application improvement has not been established.',
                              style: const TextStyle(height: 1.55),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                );
              },
            ),
            if (mine &&
                (r.issues.isNotEmpty || text(r.decision['note']).isNotEmpty))
              ExpansionTile(
                key: PageStorageKey('review-note-${latest.id}'),
                tilePadding: EdgeInsets.zero,
                title: Text(
                  r.issues.isEmpty
                      ? 'Reviewer’s full note'
                      : 'Reviewer’s full note (${r.issues.length} open ${r.issues.length == 1 ? 'issue' : 'issues'})',
                ),
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 12),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (text(r.decision['note']).isNotEmpty)
                            MarkdownText(text(r.decision['note'])),
                          if (r.issues.isNotEmpty)
                            MarkdownText(
                              r.issues.map((i) => '- $i').join('\n'),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            if (mine) ...evidenceFollowup(r.evidenceFollowup),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                TextButton(
                  onPressed: () => openExecution(
                    context,
                    c,
                    p!.id,
                    latest.id,
                    tab: 'Review',
                  ),
                  child: const Text('Read result and evidence'),
                ),
                if (delivered != null) ...[
                  Icon(
                    delivered.attention
                        ? Icons.warning_amber_rounded
                        : Icons.mark_email_read_outlined,
                    size: 16,
                    color: delivered.attention ? toneColor(Tone.warn) : _muted,
                  ),
                  Text(
                    delivered.text,
                    key: const Key('delivery-status'),
                    style: TextStyle(
                      color: delivered.attention
                          ? toneColor(Tone.warn)
                          : _muted,
                      fontSize: 13.5,
                    ),
                  ),
                  TextButton(
                    onPressed: () => openExecution(
                      context,
                      c,
                      p!.id,
                      latest.id,
                      tab: 'Delivery',
                    ),
                    child: const Text('View delivery details'),
                  ),
                ],
              ],
            ),
      ];
      if (corrected) {
        return card(
          key: const Key('latest-result'),
          ExpansionTile(
            key: PageStorageKey('previous-run-${latest.id}'),
            tilePadding: EdgeInsets.zero,
            expandedCrossAxisAlignment: CrossAxisAlignment.start,
            title: const Text(
              'Previous run: issues being addressed',
              style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
            ),
            subtitle: Text(
              'Its independent review, as recorded: ${verdict.label}. The correction in progress gets its own review. ${shortTitle(latest.title, max: 90)}',
              key: const Key('previous-run-verdict'),
              style: const TextStyle(color: _muted, height: 1.4),
            ),
            children: content,
          ),
        );
      }
      return card(
        key: const Key('latest-result'),
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            cardTitle(
              active != null ? 'Previous run & review' : 'Latest result & review',
              trailing: active != null ? StatusChip(verdict.label, verdict.tone) : null,
            ),
            ...content,
            if (reworking)
              ExpansionTile(
                key: PageStorageKey('reworked-run-${latest.predecessorId}'),
                tilePadding: EdgeInsets.zero,
                expandedCrossAxisAlignment: CrossAxisAlignment.start,
                title: const Text('Previous run: issues being addressed'),
                subtitle: Text(
                  'Its independent review, as recorded: ${reworked == null ? 'in its details' : reviewOf(reworked, null).label}. This correction\'s own review decides whether those issues are resolved.',
                  key: const Key('previous-run-verdict'),
                  style: const TextStyle(color: _muted, height: 1.4),
                ),
                children: [
                  if (reworked != null) paragraph(shortTitle(reworked.title, max: 220)),
                  TextButton(
                    onPressed: () => openExecution(context, c, p!.id, latest.predecessorId, tab: 'Review'),
                    child: const Text('Read its review and evidence'),
                  ),
                ],
              ),
          ],
        ),
      );
    },
  );
}
