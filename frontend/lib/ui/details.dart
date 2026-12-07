import 'dart:convert';

import 'package:flutter/material.dart';

import '../data/models.dart';

import 'package:signals_flutter/signals_flutter.dart';

import '../state/diagnostics.dart';
import '../state/monitor_controller.dart';
import 'common.dart';
import 'dashboard.dart' show deliveryEvidence, workEvidence;
import '../state/presentation.dart';
import 'live_log.dart';
import 'markdown.dart';

class DetailsPage extends StatefulWidget {
  const DetailsPage({
    super.key,
    required this.c,
    required this.project,
    required this.executionId,
    this.initialTab,
  });
  final MonitorController c;
  final String project, executionId;
  final String? initialTab;
  @override
  State<DetailsPage> createState() => _DetailsPageState();
}

class _DetailsPageState extends State<DetailsPage> {
  String tab = 'Instructions', error = '', query = '';
  Json? data;
  int generation = 0;
  bool loading = false;
  final output = TextEditingController(), search = TextEditingController();
  static const paths = {
    'Instructions': 'prompt',
    'Logs': 'events',
    'Tests': '',
    'Code': 'files',
    'Review': 'review',
    'Results': 'results',
  };
  @override
  void initState() {
    super.initState();
    tab = widget.initialTab ?? tab;
    load();
  }

  @override
  void dispose() {
    generation++;
    output.dispose();
    search.dispose();
    super.dispose();
  }

  Future<void> load({String? suffix}) async {
    final token = ++generation;
    if (tab == 'Delivery' || tab == 'Progress') {
      setState(() {
        data = {};
        error = '';
        loading = false;
      });
      return;
    }
    setState(() => loading = true);
    try {
      final path = tab == 'Diagnostics'
          ? 'diagnostics'
          : 'executions/${Uri.encodeComponent(widget.executionId)}${(suffix ?? paths[tab] ?? '').isEmpty ? '' : '/${suffix ?? paths[tab]}'}';
      final value = tab == 'Diagnostics'
          ? {'diagnostics': await widget.c.api.get(path)}
          : await widget.c.api.get(path);
      final actualProject = text(
        value['project'],
        text(object(value['execution'])['project']),
      );
      final actualId = text(
        value['execution_id'],
        text(object(value['execution'])['id']),
      );
      if (actualProject.isNotEmpty && actualProject != widget.project ||
          actualId.isNotEmpty && actualId != widget.executionId) {
        throw StateError(
          'Evidence identity did not match the selected project and execution.',
        );
      }
      if (mounted && token == generation) {
        setState(() {
          data = value;
          error = '';
        });
      }
    } catch (e) {
      if (mounted && token == generation) setState(() => error = '$e');
    } finally {
      if (mounted && token == generation) setState(() => loading = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('Details'),
      actions: [
        IconButton(
          tooltip: 'Refresh this execution evidence',
          onPressed: load,
          icon: const Icon(Icons.refresh),
        ),
      ],
    ),
    body: SelectionArea(
      child: pageBody('details-${widget.executionId}', [
        metadata(
          'Project / execution',
          '${widget.project} / ${widget.executionId}',
        ),
        if (data != null) ...[
          () {
            final execData = object(data?['execution'] ?? data);
            final a = text(execData['agent']);
            final req =
                text(execData['requested_model'], text(execData['model']));
            final rep = text(execData['reported_model']);
            final isVerified = rep.isNotEmpty && rep != 'unverified';
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                metadata('Agent', agentDisplayName(a.isNotEmpty ? a : null)),
                metadata(
                  isVerified ? 'Model' : 'Requested model',
                  isVerified
                      ? rep
                      : (req.isNotEmpty ? req : 'Model not recorded'),
                ),
              ],
            );
          }(),
        ],
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [...paths.keys, 'Progress', 'Delivery', 'Diagnostics']
              .map(
                (name) => ChoiceChip(
                  label: Text(name),
                  selected: tab == name,
                  onSelected: (_) {
                    setState(() {
                      tab = name;
                      data = null;
                      query = '';
                      search.clear();
                    });
                    load();
                  },
                ),
              )
              .toList(),
        ),
        const SizedBox(height: 18),
        if (loading) const Text('Reading this evidence…'),
        if (error.isNotEmpty) paragraph(error),
        if (data != null && tab != 'Delivery' && tab != 'Progress') ...[
          TextField(
            key: const Key('evidence-search'),
            controller: search,
            decoration: const InputDecoration(
              labelText: 'Find in this evidence page',
            ),
            onChanged: (v) => setState(() => query = v),
          ),
          const SizedBox(height: 12),
          if (tab == 'Results' &&
              text(object(data?['agent_summary'] ?? data?['claude_summary'])['text']).isNotEmpty)
            section('${agentDisplayName(text(object(data?['execution'] ?? data)['agent']))}’s report (not independently verified)', [
              MarkdownText(text(object(data?['agent_summary'] ?? data?['claude_summary'])['text'])),
            ]),
          if (tab == 'Review' &&
              text(object(data?['decision'])['note']).isNotEmpty)
            section('Reviewer’s note', [
              MarkdownText(text(object(data?['decision'])['note'])),
            ]),
          if (tab == 'Review' && object(data?['completion_lifecycle']).isNotEmpty)
            section('Closure and continuation', lifecycleRows(object(data?['completion_lifecycle']))),
          if (tab == 'Review' && object(data?['timeline']).isNotEmpty)
            section('Completion timeline (Pacific time)', timelineRows(object(data?['timeline']))),
          if (tab == 'Instructions' && query.isEmpty)
            MarkdownText(visibleText())
          else if (tab != 'Logs' || data?['events'] == null)
            Text(
              visibleText().isEmpty && query.isNotEmpty
                  ? 'No matching lines in this evidence page.'
                  : visibleText(),
              style: TextStyle(
                fontFamily: tab == 'Instructions' ? null : 'monospace',
                fontSize: tab == 'Instructions' ? null : 13,
                height: 1.55,
              ),
            ),
        ],
        if (tab == 'Delivery')
          SignalBuilder(
            builder: (context) {
              final p = widget.c.project,
                  summary = widget.c.resultSummary.value;
              final mine =
                  p?.latestResult?.id == widget.executionId &&
                  object(summary['execution'])['id'] == widget.executionId &&
                  object(summary['delivery']).isNotEmpty;
              return section('Completion delivery', [
                if (!mine)
                  paragraph(
                    'Delivery chronology is recorded for the latest result only, and is not loaded for this execution.',
                  )
                else ...[
                  ...deliveryEvidence(
                    object(summary['delivery']),
                    postReview: currentPostReview(
                      p,
                      widget.c.automation.value,
                      widget.c.review.value,
                    ),
                  ),
                ],
              ]);
            },
          ),
        if (tab == 'Progress')
          SignalBuilder(
            builder: (context) {
              final progress = widget.c.progress.value;
              final mine =
                  object(progress['execution'])['id'] == widget.executionId;
              return section('Recorded progress and activity', [
                if (!mine)
                  paragraph(
                    'Live progress is recorded for the execution shown on Overview only.',
                  )
                else
                  ...workEvidence(progress),
              ]);
            },
          ),
        if (tab == 'Logs')
          LiveLog(
            key: ValueKey(widget.executionId),
            c: widget.c,
            executionId: widget.executionId,
            snapshot: data,
            query: query,
            onReset: () {
              generation++;
              setState(() => loading = false);
            },
            onOutput: (seq) {
              output.text = '$seq';
              load(suffix: 'output?seq=$seq');
            },
          ),
        if (tab == 'Logs' && data?['next_offset'] != null)
          TextButton(
            onPressed: () => load(
              suffix:
                  'output?seq=${data!['seq']}&offset=${data!['next_offset']}',
            ),
            child: const Text('Load next stored output page'),
          ),
        if (tab == 'Diagnostics')
          SignalBuilder(
            builder: (context) => section('Session', [
              metadata(
                'Account',
                widget.c.overview.value?.owner == true
                    ? 'Signed in as owner'
                    : 'Signed in without owner approval capabilities',
              ),
              // Technical only: how this page reached the Bridge, never where you are.
              metadata(
                'Connection',
                widget.c.overview.value?.readOnly == true
                    ? 'Relayed HTTPS session'
                    : 'Direct connection to the Bridge',
              ),
            ]),
          ),
        if (tab == 'Diagnostics')
          SignalBuilder(
            builder: (context) {
              final records = DisplayDiagnostics.instance.records.value;
              return section('Display diagnostics (this browser session)', [
                if (records.isEmpty)
                  paragraph(
                    'No display or data problems have been recorded in this session.',
                  ),
                for (final r in records)
                  ExpansionTile(
                    key: PageStorageKey('diagnostic-${r.reference}'),
                    title: Text(
                      '${r.reference} · ${r.kind} · seen ${r.count}×',
                    ),
                    subtitle: Text(r.summary),
                    children: [
                      paragraph(
                        r.detail.isEmpty
                            ? 'No further technical detail was captured.'
                            : r.detail,
                      ),
                      metadata('First seen', r.firstAt.toIso8601String()),
                      metadata('Last seen', r.lastAt.toIso8601String()),
                    ],
                  ),
              ]);
            },
          ),
        if (tab == 'Logs') ...[
          const SizedBox(height: 16),
          TextField(
            key: const Key('tool-event-number'),
            controller: output,
            decoration: const InputDecoration(
              labelText: 'Tool event number for complete stored output',
            ),
            keyboardType: TextInputType.number,
          ),
          TextButton(
            onPressed: () {
              final seq = int.tryParse(output.text);
              if (seq != null) load(suffix: 'output?seq=$seq');
            },
            child: const Text('Read complete tool output'),
          ),
        ],
        if (tab == 'Code' && data != null)
          for (final file in objects(data!['files']))
            TextButton(
              onPressed: () => load(
                suffix:
                    'diff?path=${Uri.encodeQueryComponent(text(file['path']))}',
              ),
              child: Text('Open ${text(file['path'])}'),
            ),
      ]),
    ),
  );
  String visibleText() {
    final full = tab == 'Instructions'
        ? text(data?['prompt'], 'Complete instructions are unavailable.')
        : const JsonEncoder.withIndent('  ').convert(
            tab == 'Review' &&
                    query.isEmpty &&
                    text(object(data?['decision'])['note']).isNotEmpty
                ? {
                    ...?data,
                    'decision': {
                      ...object(data?['decision']),
                      'note': '(shown above)',
                    },
                  }
                : data,
          );
    return query.isEmpty
        ? full
        : full
              .split('\n')
              .where((line) => line.toLowerCase().contains(query.toLowerCase()))
              .join('\n');
  }
}

void openExecution(
  BuildContext context,
  MonitorController c,
  String project,
  String executionId, {
  String? tab,
}) {
  c.inspectedExecutions[project] = executionId;
  Navigator.push(
    context,
    MaterialPageRoute<void>(
      builder: (_) => DetailsPage(
        c: c,
        project: project,
        executionId: executionId,
        initialTab: tab,
      ),
    ),
  );
}

void showAssignment(
  BuildContext context,
  MonitorController c,
  Assignment p,
  String project,
) {
  final a = c.automation.peek();
  final reason = a?.project == project && a?.assignment?.id == p.id
      ? a!.blocker
      : '';
  openPage(
    context,
    'Full instructions',
    pageBody('proposal-${p.id}', [
      metadata('Project', project),
      metadata('Agent', p.agentDisplayNameText),
      metadata('Model', p.model.isNotEmpty ? p.model : 'Project default'),
      if (p.effort.isNotEmpty) metadata('Effort', p.effort),
      metadata(
        'Predecessor / review',
        '${p.predecessor} / ${text(p.raw['review_outcome'])}',
      ),
      metadata('Proposal', p.id),
      if (reason.isNotEmpty) metadata('Recorded hold reason', reason),
      paragraph('Acceptance criteria'),
      paragraph(p.criteria),
      const Divider(),
      Text(p.instructions, style: const TextStyle(height: 1.6)),
      if (p.executionId.isNotEmpty)
        TextButton(
          onPressed: () => openExecution(context, c, project, p.executionId),
          child: const Text(
            'View exact submitted instructions and execution evidence',
          ),
        ),
    ]),
  );
}

/// The finished execution's closure as separate facts: task, independent review, candidate result,
/// closure, saved proposal and successor. None implies another.
List<Widget> lifecycleRows(Json l) {
  final agent = text(l['agent']);
  final taskLabel =
      agent.isNotEmpty ? '${agentDisplayName(agent)} task' : 'Agent task';
  final taskData = object(l['agent_task'] ?? l['claude_task']);
  return [
    metadata(
      taskLabel,
      '${text(taskData['state'])}${taskData['local'] == null ? '' : ' · ${text(taskData['local'])}'}',
    ),
    metadata('Independent review', text(object(l['independent_review'])['text'])),
    metadata('Quality gates', text(object(l['quality_gates'])['text'])),
    metadata('Disposition', text(object(l['disposition'])['text'])),
    metadata('Candidate result', text(l['candidate_result'])),
    metadata('Closure / continuation', text(object(l['closure'])['text'])),
    for (final b in objects(object(l['closure'])['blockers']))
      metadata('Blocker ${text(b['evidence_id'])}', '${text(b['classification'])}: ${text(b['reason'])}'),
    metadata('Next proposal', text(object(l['next_proposal'])['text'])),
    metadata('Successor', text(object(l['successor'])['text'])),
  ];
}

/// Each recorded timestamp with its own source, in America/Los_Angeles with the machine UTC value beneath. Unknown stays
/// unknown: publication and endpoint acceptance are never labelled as ChatGPT's receipt.
List<Widget> timelineRows(Json timeline) => [
  if (text(timeline['report_opening']).isNotEmpty) paragraph(text(timeline['report_opening'])),
  for (final item in objects(timeline['items']))
    metadata(
      text(item['label']),
      item['at'] == null
          ? 'unknown (not recorded)'
          : '${text(item['local'])}  ·  ${text(item['at'])} UTC  ·  ${text(item['source'])}',
    ),
  metadata(
    'ChatGPT receipt',
    'unknown. ${text(object(timeline['chatgpt_receipt'])['note'])}',
  ),
];
