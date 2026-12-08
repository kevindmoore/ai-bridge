import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/overview_model.dart';
import 'common.dart';
import 'details.dart';
import 'overview.dart' show StatusChip, toneColor;
import 'owner_actions.dart' show DecisionPage, plainText;

// Project chips, the undelivered-completion warning, and the Notifications and Approvals lists.
// Each reads the same overview and approvals data as the backup HTML Monitor.

/// The Bridge's delivery health for the selected project's latest completion: when ChatGPT has neither received nor
/// reviewed it, the owner has to act (the HTML Monitor's "Completion not delivered to ChatGPT").
({String title, String detail})? undeliveredCompletion(Project? p) {
  final health = object(object(p?.raw['integration'])['health']);
  if (health['needs_owner_action'] != true) return null;
  return (
    title: 'Completion not delivered to ChatGPT',
    detail: text(
      health['recommended_action'],
      'ChatGPT has not received or reviewed this completion. Ask it to call get_pending_handoff for this project.',
    ),
  );
}

/// Plain facts about the selected project: branch, automation, model and effort, and the event subscription.
class ProjectChips extends StatelessWidget {
  const ProjectChips({super.key, required this.project, this.automationState});
  final Project project;
  final String? automationState;
  @override
  Widget build(BuildContext context) {
    final cfg = object(project.raw['config']);
    final branches = (cfg['allowed_branches'] is List ? cfg['allowed_branches'] as List : const [])
        .whereType<String>()
        .toList();
    final branch = text(cfg['branch']).isNotEmpty
        ? 'Branch ${cfg['branch']}'
        : branches.isNotEmpty
        ? 'Branches ${branches.join(', ')}'
        : 'Any branch';
    final state = automationState ?? project.automation;
    final subscription = text(object(project.raw['integration'])['subscription']);
    final undelivered = undeliveredCompletion(project);
    return Tooltip(
      message: text(cfg['path']),
      child: Wrap(
        key: const Key('project-chips'),
        spacing: 8,
        runSpacing: 6,
        children: [
          _plain(branch),
          StatusChip(
            'Automation $state',
            state == 'enabled' ? Tone.good : state == 'stopped' ? Tone.bad : Tone.warn,
            key: const Key('chip-automation'),
            icon: Icons.smart_toy_outlined,
          ),
          _plain('${text(cfg['model'], 'default model')} · ${text(cfg['effort'], 'default effort')}'),
          if (subscription.isNotEmpty && subscription != 'subscribed')
            _plain(
              subscription == 'expired' ? 'Events: subscription expired' : 'Events: not subscribed',
              key: const Key('chip-events'),
            ),
          if (undelivered != null)
            StatusChip(
              undelivered.title,
              Tone.warn,
              key: const Key('chip-undelivered'),
              icon: Icons.mark_email_unread_outlined,
            ),
        ],
      ),
    );
  }

  Widget _plain(String label, {Key? key}) => Container(
    key: key,
    padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: const Color(0xff34414b)),
    ),
    child: Text(label, style: const TextStyle(fontSize: 13, color: Color(0xffc3ced6))),
  );
}

/// One notification: a finished run waiting for review, or a run that failed, was interrupted or was cancelled.
class Notice {
  const Notice({required this.id, required this.project, required this.name, required this.text, required this.exec});
  final String id, project, name, text, exec;
}

/// The same notices the HTML Monitor lists, from the overview.
List<Notice> notices(Overview? o) {
  if (o == null) return const [];
  String nameOf(String id) => o.projects.where((p) => p.id == id).firstOrNull?.name ?? id;
  return [
    for (final item in objects(o.raw['awaiting_review']))
      Notice(
        id: 'review:${text(item['execution_id'])}',
        project: text(item['project_id']),
        name: nameOf(text(item['project_id'])),
        text: 'finished (${text(item['final_state'], 'completed')}) and is ready for independent review',
        exec: text(item['execution_id']),
      ),
    for (final p in o.projects)
      if (object(object(p.raw['control'])['latest_execution']) case final l
          when l.isNotEmpty &&
              (l['owner_cancelled'] == true || const ['failed', 'interrupted'].contains(l['lifecycle'])))
        Notice(
          id: 'end:${text(l['id'])}',
          project: p.id,
          name: p.name,
          text: l['owner_cancelled'] == true
              ? 'execution cancelled by owner (recovery needs authorization)'
              : 'execution ${text(l['lifecycle'])}',
          exec: text(l['id']),
        ),
  ];
}

/// The app bar's Notifications and Approvals buttons. A badge counts what is new: notices from other projects not yet
/// dismissed, and open owner decisions in every project.
class HeaderButtons extends StatelessWidget {
  const HeaderButtons({super.key, required this.c, required this.compact});
  final MonitorController c;
  final bool compact;

  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final all = notices(c.overview.value);
      final dismissed = c.dismissedNotices.value;
      final unread = all.where((n) => !dismissed.contains(n.id) && n.project != c.selected.value).length;
      final open = c.allDecisions.value.length;
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _button(
            key: const Key('notifications-button'),
            label: 'Notifications',
            icon: Icons.notifications_outlined,
            count: unread,
            tooltip: 'Notifications from all projects',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => NotificationsPage(c: c)),
            ),
          ),
          _button(
            key: const Key('approvals-button'),
            label: 'Approvals',
            icon: Icons.gavel_outlined,
            count: open,
            tooltip: 'Owner approvals in all projects',
            onPressed: () => Navigator.push(
              context,
              MaterialPageRoute<void>(builder: (_) => ApprovalsPage(c: c)),
            ),
          ),
        ],
      );
    },
  );

  Widget _button({
    required Key key,
    required String label,
    required IconData icon,
    required int count,
    required String tooltip,
    required VoidCallback onPressed,
  }) {
    final badge = Badge(
      isLabelVisible: count > 0,
      label: Text('$count'),
      child: Icon(icon),
    );
    final semantics = count > 0 ? '$label, $count new' : label;
    return Tooltip(
      message: tooltip,
      child: Semantics(
        label: semantics,
        button: true,
        enabled: true,
        onTap: onPressed,
        excludeSemantics: true,
        child: compact
            ? IconButton(key: key, visualDensity: VisualDensity.compact, onPressed: onPressed, icon: badge)
            : TextButton.icon(key: key, onPressed: onPressed, icon: badge, label: Text(label)),
      ),
    );
  }
}

class NotificationsPage extends StatelessWidget {
  const NotificationsPage({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Notifications')),
    body: SelectionArea(
      child: SignalBuilder(
        builder: (context) {
          final all = notices(c.overview.value);
          final dismissed = c.dismissedNotices.value;
          return pageBody('notifications', [
            if (all.isEmpty) paragraph('No notifications.'),
            for (final n in all)
              ListTile(
                key: ValueKey('notice-${n.id}'),
                contentPadding: EdgeInsets.zero,
                title: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: n.name, style: const TextStyle(fontWeight: FontWeight.w700)),
                      TextSpan(text: ' ${n.text}'),
                    ],
                  ),
                  style: TextStyle(color: dismissed.contains(n.id) ? const Color(0xffa7b5c0) : null),
                ),
                subtitle: n.project == c.selected.value ? const Text('This project') : null,
                trailing: Wrap(
                  spacing: 4,
                  children: [
                    TextButton(
                      onPressed: () {
                        if (n.project != c.selected.value) c.selectProject(n.project);
                        openExecution(context, c, n.project, n.exec);
                      },
                      child: const Text('Open'),
                    ),
                    if (!dismissed.contains(n.id))
                      TextButton(
                        onPressed: () => c.dismissNotice(n.id),
                        child: const Text('Dismiss'),
                      ),
                  ],
                ),
              ),
          ]);
        },
      ),
    ),
  );
}

/// Open owner decisions in every project. Opening one selects its project first, so the decision page reads that
/// project's current state.
class ApprovalsPage extends StatelessWidget {
  const ApprovalsPage({super.key, required this.c});
  final MonitorController c;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Owner approvals')),
    body: SelectionArea(
      child: SignalBuilder(
        builder: (context) {
          final open = c.allDecisions.value;
          return pageBody('approvals', [
            if (open.isEmpty) paragraph('No owner decisions are waiting.'),
            for (final d in open)
              ListTile(
                key: ValueKey('approval-${d.id}'),
                contentPadding: EdgeInsets.zero,
                leading: Icon(Icons.pan_tool_alt_outlined, color: toneColor(Tone.warn)),
                title: Text(
                  plainText(d.title, sentences: 1).isEmpty
                      ? 'Owner decision required'
                      : plainText(d.title, sentences: 1),
                ),
                subtitle: Text(text(d.raw['project_name'], d.project)),
                trailing: const Icon(Icons.chevron_right),
                onTap: () {
                  if (d.project != c.selected.value) c.selectProject(d.project);
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(builder: (_) => DecisionPage(c: c, decision: d)),
                  );
                },
              ),
          ]);
        },
      ),
    ),
  );
}
