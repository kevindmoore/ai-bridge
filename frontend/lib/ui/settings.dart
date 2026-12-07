import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/models.dart';
import '../state/monitor_controller.dart';
import '../state/presentation.dart';
import 'common.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key, required this.c});
  final MonitorController c;
  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final scopes = <String, OwnerScope>{};
  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final c = widget.c, readOnly = c.overview.value?.readOnly ?? true;
      final pid = c.selected.value, value = c.scope.value;
      if (value != null && value.project == pid) scopes[value.project] = value;
      final keys = scopes.keys.toList();
      final available = value != null && value.project == pid;
      return IndexedStack(
        index: available ? keys.indexOf(pid!) : keys.length,
        children: [
          for (final id in keys)
            ExcludeFocus(
              key: ValueKey(id),
              excluding: id != pid,
              child: _ScopeForm(
                key: ValueKey(id),
                c: c,
                initial: scopes[id]!,
                readOnly: readOnly,
              ),
            ),
          pageBody('settings-loading', [
            paragraph('Reading the selected project’s saved scope…'),
          ]),
        ],
      );
    },
  );
}

class _ScopeForm extends StatefulWidget {
  const _ScopeForm({
    super.key,
    required this.c,
    required this.initial,
    required this.readOnly,
  });
  final MonitorController c;
  final OwnerScope initial;
  final bool readOnly;
  @override
  State<_ScopeForm> createState() => _ScopeFormState();
}

class _ScopeFormState extends State<_ScopeForm> {
  late OwnerScope saved;
  late TextEditingController instructions;
  late TextEditingController customModel;
  String selectedAgent = 'claude';
  String selectedModel = '';
  String selectedEffort = '';
  List<Json> discoveredAgents = const [];
  double editorHeight = 320;
  String error = '';
  String agentError = '';
  bool refreshPending = false;
  @override
  void initState() {
    super.initState();
    saved = widget.initial;
    final defaults = saved.agentDefaults;
    selectedAgent = text(defaults['agent'], 'claude');
    selectedModel = text(defaults['model']);
    selectedEffort = text(defaults['effort']);
    customModel = TextEditingController(text: selectedModel);
    discoveredAgents = saved.agentOptions;
    instructions = TextEditingController(
      text: developmentText(
        saved.effort,
        text(objects(saved.raw['roots']).firstOrNull?['objective']),
      ),
    );
    _loadAgentCapabilities();
  }

  Future<void> _loadAgentCapabilities() async {
    try {
      final res = await widget.c.api.get(
        'projects/${Uri.encodeComponent(saved.project)}/agents',
      );
      final agents = objects(res['available_agents']);
      if (mounted && agents.isNotEmpty) {
        setState(() => discoveredAgents = agents);
      }
    } catch (_) {}
  }

  @override
  void didUpdateWidget(covariant _ScopeForm oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (refreshPending && widget.initial.version != saved.version) {
      saved = widget.initial;
      refreshPending = false;
    }
  }

  @override
  void dispose() {
    instructions.dispose();
    customModel.dispose();
    super.dispose();
  }

  List<Json> get _effectiveAgents =>
      discoveredAgents.isNotEmpty ? discoveredAgents : saved.agentOptions;

  Json get _currentAgentSpec =>
      _effectiveAgents
          .where((a) => text(a['agent']) == selectedAgent)
          .firstOrNull ??
      <String, dynamic>{'agent': selectedAgent};

  List<Json> get _modelsForSelectedAgent =>
      objects(_currentAgentSpec['models']);

  @override
  Widget build(BuildContext context) {
    final c = widget.c,
        p = c.overview.value?.projects
            .where((p) => p.id == saved.project)
            .firstOrNull;
    final changed =
        widget.initial.version != saved.version ||
        widget.initial.workspace != saved.workspace ||
        (p?.autonomous != null &&
            p!.autonomous != (saved.autonomy['enabled'] == true));
    final enabled =
        p?.autonomous ?? (widget.initial.autonomy['enabled'] == true);
    final savedDefaults = widget.initial.agentDefaults;
    final savedAgent = text(savedDefaults['agent'], 'claude');
    final savedModel = text(savedDefaults['model'], 'default');
    final savedEffort = text(savedDefaults['effort'], 'default');
    final agentOptions = _effectiveAgents.isNotEmpty
        ? _effectiveAgents
        : [
            {'agent': 'claude', 'display_name': 'Claude Code'},
            {'agent': 'agy', 'display_name': 'Antigravity (AGY)'},
          ];
    final modelItems = <DropdownMenuItem<String>>[
      const DropdownMenuItem(value: '', child: Text('Agent default model')),
      for (final m in _modelsForSelectedAgent)
        DropdownMenuItem(
          value: text(m['id']),
          child: Text(
            text(m['label']) != text(m['id']) && text(m['label']).isNotEmpty
                ? '${text(m['id'])} (${text(m['label'])})'
                : text(m['id']),
          ),
        ),
      if (selectedModel.isNotEmpty &&
          !_modelsForSelectedAgent.any((m) => text(m['id']) == selectedModel))
        DropdownMenuItem(
          value: selectedModel,
          child: Text('$selectedModel (configured)'),
        ),
    ];
    return pageBody('settings-${saved.project}', [
      section('Execution Agent & Model', [
        paragraph(
          'Choose the default execution agent and model for future assignments in this project. Proposed assignments freeze their resolved agent and model at proposal time; changing defaults after approval invalidates an unlaunched proposal until re-proposed or re-approved.',
        ),
        metadata('Saved default agent', savedAgent),
        metadata('Saved default model', savedModel),
        if (savedAgent == 'claude')
          metadata('Saved default effort', savedEffort),
        metadata(
          'Model reporting',
          _currentAgentSpec['reports_actual_model'] == false
              ? 'CLI does not report active model in stream-json; Bridge records reported_model as "unverified".'
              : 'CLI reports active model in stream output.',
        ),
        if (!widget.readOnly) ...[
          DropdownButtonFormField<String>(
            key: ValueKey('agent-select-${saved.project}-$selectedAgent'),
            initialValue: agentOptions.any((a) => text(a['agent']) == selectedAgent)
                ? selectedAgent
                : 'claude',
            decoration: const InputDecoration(labelText: 'Execution Agent'),
            items: [
              for (final a in agentOptions)
                DropdownMenuItem(
                  value: text(a['agent']),
                  child: Text(
                    '${text(a['display_name'], text(a['agent']))} (${text(a['agent'])})',
                  ),
                ),
            ],
            onChanged: (v) {
              if (v == null || v == selectedAgent) return;
              final nextSpec = agentOptions
                  .where((a) => text(a['agent']) == v)
                  .firstOrNull;
              final nextModel = text(nextSpec?['default_model']);
              final nextEffort = v == 'claude'
                  ? text(nextSpec?['default_effort'])
                  : '';
              setState(() {
                selectedAgent = v;
                selectedModel = nextModel;
                customModel.text = nextModel;
                selectedEffort = nextEffort;
                agentError = '';
              });
            },
          ),
          const SizedBox(height: 12),
          if (_modelsForSelectedAgent.isNotEmpty)
            DropdownButtonFormField<String>(
              key: ValueKey(
                'model-select-${saved.project}-$selectedAgent-$selectedModel',
              ),
              initialValue: selectedModel,
              decoration: const InputDecoration(
                labelText: 'Discovered / Configured Models',
              ),
              items: modelItems,
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  selectedModel = v;
                  customModel.text = v;
                  agentError = '';
                });
              },
            ),
          const SizedBox(height: 12),
          TextField(
            key: ValueKey('custom-model-${saved.project}'),
            controller: customModel,
            decoration: const InputDecoration(
              labelText: 'Model ID (leave blank for agent default)',
            ),
            onChanged: (v) => setState(() {
              selectedModel = v.trim();
              agentError = '';
            }),
          ),
          if (selectedAgent == 'claude') ...[
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey('effort-select-${saved.project}-$selectedEffort'),
              initialValue: const [
                '',
                'low',
                'medium',
                'high',
                'xhigh',
                'max',
              ].contains(selectedEffort)
                  ? selectedEffort
                  : '',
              decoration: const InputDecoration(labelText: 'Reasoning Effort'),
              items: const [
                DropdownMenuItem(value: '', child: Text('Default effort')),
                DropdownMenuItem(value: 'low', child: Text('low')),
                DropdownMenuItem(value: 'medium', child: Text('medium')),
                DropdownMenuItem(value: 'high', child: Text('high')),
                DropdownMenuItem(value: 'xhigh', child: Text('xhigh')),
                DropdownMenuItem(value: 'max', child: Text('max')),
              ],
              onChanged: (v) {
                if (v == null) return;
                setState(() {
                  selectedEffort = v;
                  agentError = '';
                });
              },
            ),
          ] else
            paragraph(
              'AGY encodes thinking level directly in the model ID (for example -low, -medium, -high). Separate effort overrides are not used.',
            ),
          if (agentError.isNotEmpty) paragraph(agentError),
          const SizedBox(height: 12),
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              FilledButton(
                key: ValueKey('save-agent-defaults-${saved.project}'),
                onPressed: saveAgentDefaults,
                child: const Text('Save Agent Defaults'),
              ),
            ],
          ),
        ],
      ]),
      section('Development Instructions', [
        paragraph(
          'Describe the objective, routine work, validation, independent review, continuation and safety boundaries. Existing operation permissions remain unchanged.',
        ),
        if (widget.readOnly)
          InputDecorator(
            key: const Key('development-instructions'),
            decoration: const InputDecoration(
              labelText: 'Development Instructions',
            ),
            child: Text(instructions.text, style: const TextStyle(height: 1.5)),
          )
        else
          SizedBox(
            height: editorHeight,
            child: TextField(
              key: const Key('development-instructions'),
              controller: instructions,
              readOnly: widget.readOnly,
              expands: true,
              maxLines: null,
              minLines: null,
              textAlignVertical: TextAlignVertical.top,
              decoration: const InputDecoration(
                labelText: 'Development Instructions',
                alignLabelWithHint: true,
              ),
            ),
          ),
        if (!widget.readOnly)
          Semantics(
            label: 'Resize Development Instructions editor',
            child: MouseRegion(
              cursor: SystemMouseCursors.resizeUpDown,
              child: GestureDetector(
                onVerticalDragUpdate: (d) => setState(
                  () => editorHeight = math.max(240, editorHeight + d.delta.dy),
                ),
                child: const SizedBox(
                  height: 28,
                  child: Center(child: Icon(Icons.drag_handle, size: 20)),
                ),
              ),
            ),
          ),
        metadata('Project', p?.name ?? saved.project),
        metadata(
          'Current mode',
          refreshPending
              ? 'Change recorded; waiting for refreshed scope'
              : enabled
              ? 'Autonomous'
              : 'Manual',
        ),
        ExpansionTile(
          key: PageStorageKey('identity-${saved.project}'),
          title: const Text('Project identity'),
          children: [
            metadata('Project ID', saved.project),
            metadata('Worktree', saved.workspace),
            metadata('Reviewed root', saved.root),
          ],
        ),
        ExpansionTile(
          key: PageStorageKey('boundary-${saved.project}'),
          title: const Text('Operation boundary and protected exclusions'),
          children: [
            paragraph(text(saved.effort['scope'], routineScope)),
            for (final exclusion in saved.exclusions) paragraph(exclusion),
          ],
        ),
        SignalBuilder(
          builder: (context) => metadata(
            'Continuation',
            widget.c.automation.value?.blocker.isNotEmpty == true
                ? blockerMessage(widget.c.automation.value!)
                : text(
                    widget.c.automation.value?.continuation['state'],
                    'No continuation recorded',
                  ),
          ),
        ),
        if (widget.readOnly)
          paragraph('These controls require the local owner on the Mac.'),
        if (changed && !refreshPending)
          paragraph(
            'The saved authority changed while you were editing. Your draft is preserved; reload the saved scope before submitting another change.',
          ),
        if (error.isNotEmpty) paragraph(error),
        if (!widget.readOnly)
          Wrap(
            spacing: 12,
            runSpacing: 12,
            children: [
              FilledButton(
                onPressed: saved.root.isEmpty || refreshPending || changed
                    ? null
                    : update,
                child: Text(
                  enabled ? 'Update Scope' : 'Enable Autonomous Development',
                ),
              ),
              if (enabled)
                OutlinedButton(
                  onPressed: refreshPending || changed ? null : () => disable(),
                  child: const Text('Disable Autonomous Development'),
                ),
            ],
          ),
        TextButton(
          onPressed: () {
            final current = c.scope.peek();
            if (current != null && current.project == saved.project) {
              setState(() {
                saved = current;
                instructions.text = developmentText(saved.effort);
                error = '';
                refreshPending = false;
              });
            }
          },
          child: const Text('Reload saved scope (replace this draft)'),
        ),
      ]),
      ExpansionTile(
        key: PageStorageKey('authorizations-${saved.project}'),
        title: const Text('Authorizations'),
        children: [
          // Authorizations in force first; used, expired, revoked or superseded ones are finished and kept in a
          // collapsed, read-only History (2026-11-24). Nothing is deleted.
          for (final grant in objects(widget.initial.raw['authorizations']))
            if (grant['state'] == 'granted')
            ExpansionTile(
              key: PageStorageKey('grant-${grant['id']}'),
              title: Text('${text(grant['state'])} · ${text(grant['scope'])}'),
              children: [
                metadata('Target', text(grant['target'])),
                metadata('Operations', '${grant['operations']}'),
                if (grant['state'] == 'granted' && !widget.readOnly)
                  TextButton(
                    onPressed: () => confirmAction(
                      context,
                      c,
                      title: 'Revoke this authorization',
                      explanation:
                          'Project ${saved.project}\n${text(grant['scope'])}\nTarget ${text(grant['target'])}\nFuture dependent launches will be refused. Running work is not cancelled.',
                      button: 'Revoke authorization',
                      action: () => c.mutate(
                        'approvals/${Uri.encodeComponent(saved.project)}/controls',
                        {
                          'action': 'revoke_authorization',
                          'authorization_id': grant['id'],
                          'expected_version': grant['version'],
                          'confirmation':
                              'Revoke ${saved.project} ${grant['id']}. Future dependent launches will be refused.',
                        },
                        'decision',
                      ),
                    ),
                    child: const Text('Revoke authorization'),
                  ),
              ],
            ),
          if (objects(widget.initial.raw['authorizations']).isNotEmpty &&
              !objects(widget.initial.raw['authorizations']).any((g) => g['state'] == 'granted'))
            paragraph('No authorization is in force.'),
          if (objects(widget.initial.raw['authorizations']).any((g) => g['state'] != 'granted'))
            ExpansionTile(
              key: PageStorageKey('authorizations-history-${saved.project}'),
              title: Text(
                'History (${objects(widget.initial.raw['authorizations']).where((g) => g['state'] != 'granted').length})',
              ),
              children: [
                for (final grant in objects(widget.initial.raw['authorizations']))
                  if (grant['state'] != 'granted')
                    ListTile(
                      key: ValueKey('grant-history-${grant['id']}'),
                      title: Text('${text(grant['state'])} · ${text(grant['scope'])}'),
                      subtitle: Text('Target ${text(grant['target'])} · Operations ${grant['operations']}'),
                    ),
              ],
            ),
          if (objects(widget.initial.raw['authorizations']).isEmpty)
            paragraph('No additional project authorizations are recorded.'),
        ],
      ),
    ]);
  }

  Future<void> update() async {
    try {
      final mapped = mapDevelopment(instructions.text, saved.effort);
      final body = {
        'action': 'enable_autonomy',
        ...mapped,
        'root_execution_id': saved.root,
        'expected_workspace': saved.workspace,
        'expected_version': saved.version,
        'confirmation':
            'Enable scoped autonomy for ${saved.project} from ${saved.root}. Routine work only; protected operations remain excluded.',
      };
      final result = saved.autonomy['enabled'] == true
          ? await widget.c.mutate(
              'approvals/${Uri.encodeComponent(saved.project)}/controls',
              body,
              'decision',
            )
          : await confirmAction(
              context,
              widget.c,
              title: 'Confirm development scope',
              explanation:
                  'Project: ${saved.project}\nWorktree: ${saved.workspace}\nRoot: ${saved.root}\n\n${instructions.text}\n\nProtected exclusions: ${saved.exclusions.join('; ')}',
              button: saved.autonomy['enabled'] == true
                  ? 'Update Scope'
                  : 'Enable Autonomous Development',
              action: () => widget.c.mutate(
                'approvals/${Uri.encodeComponent(saved.project)}/controls',
                body,
                'decision',
              ),
            );
      if (result != null && mounted) {
        final current = widget.c.scope.peek();
        if (current != null && current.project == saved.project) {
          setState(() {
            refreshPending = result['_view_refresh_failed'] == true;
            if (!refreshPending) saved = current;
          });
        }
      }
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    }
  }

  Future<void> disable() async {
    final result = await confirmAction(
      context,
      widget.c,
      title: 'Disable autonomous development',
      explanation:
          'Project: ${saved.project}\nFuture autonomous launches will be refused. Active work continues. Existing exact owner-authorized operations keep their own rules.',
      button: 'Disable Autonomous Development',
      action: () => widget.c.mutate(
        'approvals/${Uri.encodeComponent(saved.project)}/controls',
        {
          'action': 'disable_autonomy',
          'expected_version': saved.version,
          'confirmation':
              'Disable autonomous development for ${saved.project}. Running work is not stopped.',
        },
        'decision',
      ),
    );
    if (result != null && mounted) {
      final current = widget.c.scope.peek();
      if (current != null && current.project == saved.project) {
        setState(() {
          refreshPending = result['_view_refresh_failed'] == true;
          if (!refreshPending) saved = current;
        });
      }
    }
  }

  Future<void> saveAgentDefaults() async {
    final modelText = customModel.text.trim();
    final effortText = selectedAgent == 'claude' ? selectedEffort.trim() : '';
    final confirmation =
        'Set default agent for ${saved.project} to $selectedAgent (model: ${modelText.isEmpty ? 'default' : modelText}${effortText.isNotEmpty ? ', effort: $effortText' : ''}).';
    try {
      final result = await confirmAction(
        context,
        widget.c,
        title: 'Confirm default execution agent and model',
        explanation:
            'Project: ${saved.project}\nAgent: $selectedAgent\nModel: ${modelText.isEmpty ? 'default' : modelText}${effortText.isNotEmpty ? '\nEffort: $effortText' : ''}\n\nFuture assignments without an explicit override will use this configuration.',
        button: 'Save Agent Defaults',
        action: () => widget.c.mutate(
          'approvals/${Uri.encodeComponent(saved.project)}/controls',
          {
            'action': 'set_agent_defaults',
            'agent': selectedAgent,
            if (modelText.isNotEmpty) 'model': modelText,
            if (effortText.isNotEmpty) 'effort': effortText,
            'confirmation': confirmation,
          },
          'decision',
        ),
      );
      if (result != null && mounted) {
        final current = widget.c.scope.peek();
        if (current != null && current.project == saved.project) {
          setState(() {
            saved = current;
            agentError = '';
          });
        }
      }
    } catch (e) {
      if (mounted) setState(() => agentError = '$e');
    }
  }
}
