import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/assignment_draft.dart';
import 'common.dart';

class StartTaskPage extends StatefulWidget {
  const StartTaskPage({super.key, required this.c, required this.project});
  final MonitorController c;
  final Project project;
  @override
  State<StartTaskPage> createState() => _StartTaskPageState();
}

class _StartTaskPageState extends State<StartTaskPage> {
  final assignment = TextEditingController(),
      objective = TextEditingController(),
      criteria = TextEditingController(),
      customModel = TextEditingController();
  Json? types;
  Json? agentData;
  String relationship = '', error = '';
  String selectedAgent = '';
  String selectedModel = '';
  String selectedEffort = '';
  bool review = false, sending = false;
  final form = GlobalKey<FormState>();
  Json get choice =>
      objects(types?['options'])
          .where((x) => x['value'] == relationship)
          .firstOrNull ??
      {};
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    try {
      final value = await widget.c.api.get(
        'projects/${Uri.encodeComponent(widget.project.id)}/automation?repository=check',
      );
      Json? agents;
      try {
        agents = await widget.c.api.get(
          'projects/${Uri.encodeComponent(widget.project.id)}/agents',
        );
      } catch (_) {}
      if (mounted) {
        setState(() {
          types = object(value['task_types']);
          relationship = text(types!['suggested']);
          agentData = agents;
        });
      }
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  @override
  void dispose() {
    assignment.dispose();
    objective.dispose();
    criteria.dispose();
    customModel.dispose();
    super.dispose();
  }

  String get _effectiveAgent => selectedAgent.isNotEmpty
      ? selectedAgent
      : text(
          object(agentData?['agent_defaults'])['agent'],
          text(object(types?['target'])['agent'], 'claude'),
        );

  String get _effectiveModel => selectedModel.isNotEmpty
      ? selectedModel
      : text(
          object(agentData?['agent_defaults'])['model'],
          text(object(types?['target'])['model'], 'default'),
        );

  List<Json> get _availableAgents => objects(agentData?['available_agents']);

  List<Json> get _modelsForEffectiveAgent => objects(
    _availableAgents
        .where((a) => text(a['agent']) == _effectiveAgent)
        .firstOrNull?['models'],
  );

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Start Task')),
    body: pageBody('start-${widget.project.id}', [
      if (!review) ...[
        TextField(
          controller: assignment,
          minLines: 14,
          maxLines: null,
          decoration: const InputDecoration(
            labelText: 'Complete assignment',
            alignLabelWithHint: true,
          ),
        ),
        const SizedBox(height: 16),
        paragraph(
          'Suggested action: ${text(choice['label'], 'Checking project review state…')}',
        ),
        paragraph(text(choice['explanation'])),
        if (choice['blocked_because'] != null)
          paragraph('${choice['blocked_because']}'),
        ExpansionTile(
          key: const PageStorageKey('change-task-type'),
          title: const Text('Change task type'),
          children: [
            DropdownButtonFormField<String>(
              initialValue: relationship,
              items: objects(types?['options'])
                  .map(
                    (o) => DropdownMenuItem(
                      value: text(o['value']),
                      enabled: o['allowed'] == true,
                      child: Text(text(o['label'])),
                    ),
                  )
                  .toList(),
              onChanged: (v) {
                if (v != null) setState(() => relationship = v);
              },
            ),
          ],
        ),
        ExpansionTile(
          key: const PageStorageKey('change-agent-model'),
          title: const Text('Agent and model (optional override)'),
          children: [
            DropdownButtonFormField<String>(
              initialValue: selectedAgent,
              decoration: const InputDecoration(labelText: 'Execution Agent'),
              items: [
                DropdownMenuItem(
                  value: '',
                  child: Text(
                    'Project default (${text(object(agentData?['agent_defaults'])['agent'], text(object(types?['target'])['agent'], 'claude'))})',
                  ),
                ),
                const DropdownMenuItem(
                  value: 'claude',
                  child: Text('Claude Code (claude)'),
                ),
                const DropdownMenuItem(
                  value: 'agy',
                  child: Text('Antigravity (agy)'),
                ),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  selectedAgent = v;
                  selectedModel = '';
                  customModel.text = '';
                  if (v == 'agy') selectedEffort = '';
                });
              },
            ),
            if (_modelsForEffectiveAgent.isNotEmpty) ...[
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                key: ValueKey('start-model-$_effectiveAgent-$selectedModel'),
                initialValue:
                    _modelsForEffectiveAgent.any(
                      (m) => text(m['id']) == selectedModel,
                    )
                    ? selectedModel
                    : '',
                decoration: const InputDecoration(labelText: 'Select Model'),
                items: [
                  const DropdownMenuItem(
                    value: '',
                    child: Text('Default model for selected agent'),
                  ),
                  for (final m in _modelsForEffectiveAgent)
                    DropdownMenuItem(
                      value: text(m['id']),
                      child: Text(
                        text(m['label']).isNotEmpty &&
                                text(m['label']) != text(m['id'])
                            ? '${text(m['id'])} (${text(m['label'])})'
                            : text(m['id']),
                      ),
                    ),
                ],
                onChanged: (v) {
                  if (v == null) return;
                  setState(() {
                    selectedModel = v;
                    customModel.text = v;
                  });
                },
              ),
            ],
            const SizedBox(height: 12),
            TextField(
              controller: customModel,
              decoration: const InputDecoration(
                labelText: 'Model ID override (optional)',
              ),
              onChanged: (v) => setState(() => selectedModel = v.trim()),
            ),
            if (_effectiveAgent == 'claude') ...[
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: selectedEffort,
                decoration: const InputDecoration(
                  labelText: 'Effort override (optional)',
                ),
                items: const [
                  DropdownMenuItem(value: '', child: Text('Default effort')),
                  DropdownMenuItem(value: 'low', child: Text('low')),
                  DropdownMenuItem(value: 'medium', child: Text('medium')),
                  DropdownMenuItem(value: 'high', child: Text('high')),
                  DropdownMenuItem(value: 'xhigh', child: Text('xhigh')),
                  DropdownMenuItem(value: 'max', child: Text('max')),
                ],
                onChanged: (v) {
                  if (v != null) setState(() => selectedEffort = v);
                },
              ),
            ],
          ],
        ),
        FilledButton(
          onPressed: types == null || choice['allowed'] != true
              ? null
              : () {
                  if (assignment.text.trim().isEmpty) {
                    setState(() => error = 'Paste the complete assignment.');
                    return;
                  }
                  final draft = AssignmentDraft.extract(assignment.text);
                  objective.text = draft.objective;
                  criteria.text = draft.criteria;
                  setState(() {
                    review = true;
                    error = draft.reasons.values.join('\n');
                  });
                },
          child: const Text('Review assignment'),
        ),
      ] else
        Form(
          key: form,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              metadata('Project', widget.project.name),
              metadata('Worktree', text(object(types?['target'])['workspace'])),
              metadata('Branch', text(object(types?['target'])['branch'])),
              metadata('Relationship', text(choice['label'])),
              metadata('Execution agent', _effectiveAgent),
              metadata('Model', _effectiveModel),
              if (_effectiveAgent == 'claude' && selectedEffort.isNotEmpty)
                metadata('Effort', selectedEffort),
              TextFormField(
                controller: objective,
                minLines: 2,
                maxLines: null,
                decoration: const InputDecoration(
                  labelText: 'Suggested objective',
                ),
                validator: (v) => v == null || v.trim().length < 5
                    ? 'Complete the missing objective.'
                    : null,
              ),
              const SizedBox(height: 14),
              TextFormField(
                controller: criteria,
                minLines: 3,
                maxLines: null,
                decoration: const InputDecoration(
                  labelText: 'Suggested acceptance criteria',
                ),
                validator: (v) => v == null || v.trim().length < 5
                    ? 'Complete the missing acceptance criteria.'
                    : null,
              ),
              ExpansionTile(
                key: const PageStorageKey('complete-assignment'),
                title: const Text('Complete assignment'),
                children: [Text(assignment.text)],
              ),
              const SizedBox(height: 16),
              SignalBuilder(
                builder: (context) => FilledButton(
                  onPressed: sending || widget.c.unreconciled.value.isNotEmpty
                      ? null
                      : submit,
                  child: Text(
                    sending ? 'Waiting for Bridge…' : 'Confirm and launch',
                  ),
                ),
              ),
              SignalBuilder(
                builder: (context) => widget.c.unreconciled.value.isEmpty
                    ? const SizedBox.shrink()
                    : paragraph(
                        'The launch result is uncertain: the server may have started this task. The saved state is being re-read; check Current work before launching again. Nothing is resent automatically.',
                      ),
              ),
              TextButton(
                onPressed: sending
                    ? null
                    : () => setState(() => review = false),
                child: const Text('Back to assignment'),
              ),
            ],
          ),
        ),
      if (error.isNotEmpty) paragraph(error),
    ]),
  );
  Future<void> submit() async {
    if (sending || widget.c.unreconciled.peek().isNotEmpty) return;
    if (!form.currentState!.validate()) return;
    setState(() => sending = true);
    final target = object(types!['target']);
    try {
      await widget.c.mutate(
        'projects/${Uri.encodeComponent(widget.project.id)}/tasks',
        {
          'confirm': widget.project.id,
          'assignment': assignment.text.trim(),
          'objective': objective.text.trim(),
          'acceptance_criteria': criteria.text.trim(),
          'confirm_workspace': target['workspace'],
          'confirm_branch': target['branch'],
          'confirm_relationship': relationship.isEmpty ? 'new' : relationship,
          if (selectedAgent.isNotEmpty) 'agent': selectedAgent,
          if (selectedModel.isNotEmpty) 'model': selectedModel,
          if (_effectiveAgent == 'claude' && selectedEffort.isNotEmpty)
            'effort': selectedEffort,
          if (relationship.isNotEmpty) ...{
            'follows_execution_id': choice['predecessor'],
            'continuation_kind': choice['kind'],
            'expected_review_at': choice['review_at'],
            if (choice['kind'] == 'correction')
              'correction_reason': choice['correction_reason'],
          },
        },
        'launch',
        localOnly: false,
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => sending = false);
    }
  }
}
