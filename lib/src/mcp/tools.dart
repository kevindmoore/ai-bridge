import '../review/lineage.dart';
import 'dart:convert';

import '../config.dart';
import '../errors.dart';
import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../execution/manager.dart';
import '../execution/milestone_identity.dart';
import '../log.dart';
import '../monitor/milestone_registry.dart';
import '../projects/context.dart';
import '../projects/assignment_target.dart';
import '../projects/status.dart';
import '../review/autonomy.dart';
import '../review/batch.dart';
import '../review/bridge_constants.dart';
import '../review/continuation.dart';
import '../review/corrected_check.dart' show ScriptDiagnostic;
import '../review/evidence_followup.dart';
import '../review/review_claims.dart';
import '../review/successor_verification.dart' show followupLinkOf, plainRerunCommands, verificationRuns;
import '../review/owner_authorizations.dart';
import '../security/paths.dart';
import '../security/redact.dart';
import '../security/secrets.dart' show sha256Hex;
import '../agents/agent_adapter.dart' show AgentAdapter, ResolvedAgentConfig;
import 'control_tools.dart';
import 'review_tools.dart';

const diffPageChars = 40000;

/// A tool's MCP result: text for the model plus a compact structured copy.
class ToolOutput {
  ToolOutput(this.text, this.structured);

  /// A full report: the text shows [data] as JSON under [title], and the structured copy carries the SAME data, so a
  /// client that reads `structuredContent` (as MCP connectors do) gets every promised field, not a summary. [summary]
  /// keys (the stable routing identifiers) win over a same-named data key. Read-only: it only shapes the response.
  factory ToolOutput.report(
    String title,
    Map<String, Object?> data,
    Map<String, Object?> summary,
  ) => ToolOutput(
    '# $title\n\n${const JsonEncoder.withIndent(' ').convert(data)}',
    {...data, ...summary},
  );
  final String text;
  final Map<String, Object?> structured;
}

/// The bridge tools: the original five (task control and results) plus
/// the read-only review tools when [review] is set.
class BridgeTools {
  BridgeTools(
    this.config,
    this.executions, {
    this.review,
    this.batches,
    this.control,
    this.autonomy,
  });

  /// Persistent routine-development authorization, when configured.
  AutonomyControl? autonomy;

  /// Pause / stop / resume and prompt visibility, when enabled.
  ControlTools? control;

  final BridgeConfig config;
  final ExecutionManager executions;
  ReviewTools? review;

  /// User-approved multi-cycle batches; enforced only for projects that
  /// have one.
  BatchStore? batches;

  List<String> get _ids => config.activeProjects.map((p) => p.id).toList();

  List<Object?> get _security => config.authMode == AuthMode.oauth
      ? [
          {
            'type': 'oauth2',
            'scopes': ['claude.bridge'],
          },
        ]
      : [
          {'type': 'noauth'},
        ];

  Map<String, Object?> get _projectProp => {
    'type': 'string',
    'enum': _ids,
    'description':
        'Configured project id. Optional when only one project '
        'is registered (default: ${_ids.first}).',
  };

  Map<String, Object?> get _taskProperties => {
    'project': _projectProp,
    'proposal_id': {
      'type': 'string',
      'description':
          'Launch the exact durable proposal without re-entering its fields. Manual continuation requires its owner approval.',
    },
    'assignment': {
      'type': 'string',
      'minLength': 20,
      'maxLength': maxPromptChars,
      'description':
          'The complete engineering assignment for the execution agent.',
    },
    'session': {
      'type': 'string',
      'enum': ['continue', 'new'],
      'default': 'continue',
      'description':
          '"continue" resumes the project\'s previous bridge session for the selected agent (when supported); "new" starts fresh.',
    },
    'allow_repeat': {
      'type': 'boolean',
      'default': false,
      'description':
          'Set true only to deliberately rerun an identical assignment submitted in the last 30 minutes.',
    },
    'follows_execution_id': {
      'type': 'string',
      'description':
          'The reviewed execution this assignment continues (the next cycle). The bridge starts at most one execution per predecessor, so a repeated or retried request never launches a duplicate. Required inside an approved batch.',
    },
    'objective': {
      'type': 'string',
      'description':
          'What this assignment is meant to achieve (shown with the prompt on the dashboard). Required inside an approved batch.',
    },
    'hypothesis_id': {
      'type': 'string',
      'description':
          'Exact hypothesis identity from the durable proposal, when present.',
    },
    'acceptance_criteria': {
      'type': 'string',
      'description':
          'How the result will be judged. Required inside an approved batch.',
    },
    'continuation_kind': {
      'type': 'string',
      'enum': ['next', 'correction'],
      'description':
          '"correction" when this assignment corrects the predecessor your review marked needs_correction (failing tests, regressions, unmet criteria); "next" (default) after an accepted review. Under persistent autonomous development each needs one: a correction cannot follow accepted work.',
    },
    'correction_reason': {
      'type': 'string',
      'description':
          'Required with continuation_kind "correction": the verified failures this corrective assignment addresses.',
    },
    'tests_to_rerun': {
      'type': 'string',
      'description':
          'Optional, for a correction: the failing tests or checks that must be rerun and reported.',
    },
    'protected_operations_excluded': {
      'type': 'boolean',
      'description':
          'True when the predecessor hit a protected-operation denial and this assignment excludes that operation entirely (it is never retried or worked around). The denied commands are passed to the execution agent as excluded.',
    },
    ...assignmentScopeProperties,
    'shown_to_user': {
      'type': 'boolean',
      'description':
          'True when you displayed the complete assignment, objective and acceptance criteria to the user in this conversation before calling. Required (true) inside an approved batch.',
    },
    'milestone_number': {
      'type': 'integer',
      'minimum': 1,
      'description':
          'Optional engineering milestone number ("Cycle 79") this assignment belongs to. Distinct from the batch cycle and from correction attempts; never derived from the number of executions. A correction inherits its predecessor\'s.',
    },
    'milestone_name': {
      'type': 'string',
      'maxLength': 200,
      'description':
          'Optional name of the engineering milestone, for example "Native embedding qualification".',
    },
    'milestones': {
      'type': 'array',
      'maxItems': 16,
      'description':
          'Optional engineering milestones for the dashboard, in order, each with the bridge evidence that completes it. Without them the bridge derives milestones from the assignment\'s numbered work items and validation bullets.',
      'items': {
        'type': 'object',
        'properties': {
          'title': {'type': 'string', 'minLength': 3},
          'evidence': {
            'type': 'array',
            'items': {
              'type': 'object',
              'properties': {
                'kind': {
                  'type': 'string',
                  'enum': [
                    'edits',
                    'check',
                    'command',
                    'status_file',
                    'review',
                    'none',
                  ],
                },
                'match': {
                  'type': 'string',
                  'description':
                      'Path substring (edits) or command substring (check, command).',
                },
                'progress': {
                  'type': 'object',
                  'description':
                      'Live count of a command\'s JSONL output: root (project directory), file (name), total, optional key and group_by (dotted paths).',
                },
              },
              'required': ['kind'],
            },
          },
        },
        'required': ['title'],
      },
    },
  };

  List<Map<String, Object?>> definitions() => [
    {
      'name': 'get_project_status',
      'title': 'Read project STATUS.md',
      'description':
          'Read the project\'s STATUS.md in full (paged only above 60,000 '
          'characters, with an explicit notice). Also returns the latest '
          'entry headline, section labels and lines mentioning open '
          'issues, failures, evidence or next actions. Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'project': _projectProp,
          'offset': {
            'type': 'integer',
            'minimum': 0,
            'description': 'Character offset for paging very large files.',
          },
        },
        'additionalProperties': false,
      },
      'annotations': _readOnly('Read project STATUS.md'),
      'securitySchemes': _security,
    },
    {
      'name': 'get_project_context',
      'title': 'Read project instructions and git state',
      'description':
          'Bounded project briefing: configured instruction files (full when '
          'small, otherwise a heading outline), current git branch, recent '
          'commits and uncommitted-change summary, testing notes and the '
          'Claude Code safety settings. Pass section="<heading text>" to '
          'read one section of an instruction file. Never returns '
          'credentials or files outside the configured list. Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'project': _projectProp,
          'section': {
            'type': 'string',
            'description':
                'Return only the instruction-file section whose '
                'heading contains this text.',
          },
          'file': {
            'type': 'string',
            'description':
                'Restrict the section search to this configured '
                'instruction/context file.',
          },
        },
        'additionalProperties': false,
      },
      'annotations': _readOnly('Read project context'),
      'securitySchemes': _security,
    },
    {
      'name': 'get_agent_capabilities',
      'title': 'Inspect available execution agents and models',
      'description':
          'Read-only inspection of the project\'s default execution agent, '
          'model and effort, plus every registered agent adapter (claude, '
          'agy) with its installed CLI version, availability for unattended '
          'work, discovered/configured model IDs, effort levels, whether the '
          'CLI independently reports the active model in its output stream, '
          'and permission enforcement details. Call this before choosing an '
          'agent or model override so you never guess CLI flags or model IDs.',
      'inputSchema': {
        'type': 'object',
        'properties': {'project': _projectProp},
        'additionalProperties': false,
      },
      'annotations': _readOnly('Inspect execution agent capabilities'),
      'securitySchemes': _security,
    },
    {
      'name': 'run_agent_task',
      'title': 'Run an engineering task with the configured or selected agent',
      'description':
          'Start an unattended engineering execution in the configured '
          'project using the project\'s default agent/model or an optional '
          'per-assignment agent ("claude" or "agy"), model, and effort '
          'override. Call get_agent_capabilities to inspect available '
          'adapters and valid model IDs first. Enforces the same '
          'continuation, preparation-blocker, owner-authorization, project '
          'locking (one active execution per project) and single-successor '
          'gates as run_claude_task. When launching an approved proposal '
          '(proposal_id), the frozen agent/model/effort from that proposal '
          'is used and cannot be overridden without re-proposing.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          ..._taskProperties,
          BridgeKeys.agent: {
            'type': 'string',
            'enum': AgentIds.supported,
            'description':
                'Optional execution agent override ("claude" or "agy"). Defaults to the project\'s configured default agent.',
          },
          BridgeKeys.model: {
            'type': 'string',
            'description':
                'Optional model ID override supported by the selected agent (inspect get_agent_capabilities).',
          },
          BridgeKeys.effort: {
            'type': 'string',
            'enum': allowedClaudeEfforts.toList(),
            'description':
                'Optional effort override for agents that support separate effort levels (claude only; agy encodes thinking level in the model ID).',
          },
        },
        'anyOf': [
          {
            'required': ['assignment'],
          },
          {
            'required': ['proposal_id'],
          },
        ],
        'additionalProperties': false,
      },
      'annotations': {
        'title': 'Run engineering agent task',
        'readOnlyHint': false,
        'destructiveHint': true,
        'idempotentHint': false,
        'openWorldHint': true,
      },
      'securitySchemes': _security,
    },
    {
      'name': 'run_claude_task',
      'title': 'Run a Claude Code engineering task',
      'description':
          'Backward-compatible Claude-only entry point: starts Claude Code '
          '(non-interactive, auto permission mode with dangerous operations '
          'denied) in the configured project with a substantial engineering '
          'assignment. Uses the exact same gates, locking and execution '
          'history as run_agent_task, and refuses non-Claude agents or '
          'proposals frozen for another agent (use run_agent_task for AGY '
          'or model overrides). BEFORE calling, show the user in your reply '
          'the complete assignment (untruncated), its objective, its '
          'acceptance criteria, the cycle number in an approved batch, and '
          'whether it starts automatically under existing authorization.',
      'inputSchema': {
        'type': 'object',
        'properties': _taskProperties,
        'anyOf': [
          {
            'required': ['assignment'],
          },
          {
            'required': ['proposal_id'],
          },
        ],
        'additionalProperties': false,
      },
      'annotations': {
        'title': 'Run Claude Code task',
        'readOnlyHint': false,
        'destructiveHint': true,
        'idempotentHint': false,
        'openWorldHint': true,
      },
      'securitySchemes': _security,
    },
    {
      'name': 'get_task_result',
      'title': 'Get Claude Code task result',
      'description':
          'Execution state (queued, running, completed, failed, cancelled) '
          'with live progress while running. When finished: Claude Code\'s '
          'final response (its own, unverified claims), and evidence the '
          'bridge verified itself: exit status, the git diff of exactly '
          'what the task changed, whether STATUS.md changed plus its '
          'updated text, test commands observed in the transcript, '
          'bridge-run verification commands, permission denials and '
          'errors. Defaults to the project\'s latest execution. Read-only.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'execution_id': {'type': 'string'},
          'project': _projectProp,
          'wait_seconds': {
            'type': 'integer',
            'minimum': 0,
            'maximum': 100,
            'default': 0,
            'description':
                'Wait up to this long for a running task to '
                'finish before answering.',
          },
          'include_status': {'type': 'boolean', 'default': true},
          'include_diff': {'type': 'boolean', 'default': true},
          'diff_offset': {
            'type': 'integer',
            'minimum': 0,
            'description': 'Character offset for paging a large diff.',
          },
        },
        'additionalProperties': false,
      },
      'annotations': _readOnly('Get Claude Code task result'),
      'securitySchemes': _security,
    },
    {
      'name': 'stop_claude_task',
      'title': 'Stop the running Claude Code task',
      'description':
          'Stop the active Claude Code execution (by id, or the project\'s '
          'active one): SIGTERM to its whole process group, then SIGKILL '
          'after a grace period. Logs and partial evidence are kept and '
          'remain available from get_task_result. Cancels ONLY this execution: '
          'the automation state (enabled, paused, stopped) is not changed and '
          'the cancelled work is never restarted automatically.',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'execution_id': {'type': 'string'},
          'project': _projectProp,
          'reason': {'type': 'string', 'maxLength': 500},
        },
        'additionalProperties': false,
      },
      'annotations': {
        'title': 'Stop Claude Code task',
        'readOnlyHint': false,
        'destructiveHint': true,
        'idempotentHint': true,
        'openWorldHint': false,
      },
      'securitySchemes': _security,
    },
    {
      'name': 'request_evidence_followup',
      'title': 'Plan or launch an evidence-only verification follow-up',
      'description':
          'Any authenticated caller (ChatGPT over OAuth, or the local CLI); never a review token. Links a '
          'verification-only assignment to a finished, independently reviewed execution whose evidence items are '
          'still open, for the items you select (default: every open item). The Bridge writes the assignment itself: '
          're-run each item\'s retained command in plain form, one command per call, changing no file. '
          'apply=false (the default) is a read-only preview of the items, the exact commands and the assignment. '
          'apply=true needs a followup_id (8-80 characters: letters, digits, . _ : -), records the plan on the '
          'execution (audited) and launches it through exactly the run_claude_task gates (project authority, '
          'owner authorizations, batches, autonomy, one successor per predecessor) as the next run of that '
          'execution\'s verification chain; a refused launch keeps the plan with the reason, and repeating the '
          'same followup_id retries it or returns the run it started. A later follow-up may cover what an earlier '
          'attempt left open; every attempt is kept. It never changes the review, its acceptance or any approval, '
          'and closes nothing by itself: afterwards reconcile_execution_evidence verifies each re-run against its '
          'original item and retained inputs. Show the user the assignment before apply (shown_to_user=true).',
      'inputSchema': {
        'type': 'object',
        'properties': {
          'project': _projectProp,
          'execution_id': {'type': 'string', 'description': 'The finished execution whose open evidence items need verification.'},
          'items': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'Open evidence items to verify (ev_N, or ev_N/step for a retained validator step). Default: all open items.',
          },
          'followup_id': {'type': 'string', 'description': 'Your idempotency key; required with apply=true.'},
          'apply': {'type': 'boolean', 'default': false},
          'shown_to_user': {'type': 'boolean', 'description': 'True when you showed the user the complete assignment from the preview.'},
        },
        'required': ['execution_id'],
        'additionalProperties': false,
      },
      'annotations': {
        'title': 'Plan or launch an evidence follow-up',
        'readOnlyHint': false,
        'destructiveHint': false,
        'idempotentHint': true,
        'openWorldHint': true,
      },
      'securitySchemes': _security,
    },
    ...?review?.definitions(_projectProp, _security),
    ...?control?.definitions(_projectProp, _security),
  ];

  static Map<String, Object?> _readOnly(String title) => {
    'title': title,
    'readOnlyHint': true,
    'destructiveHint': false,
    'idempotentHint': true,
    'openWorldHint': false,
  };

  /// [caller] is the request's identity as the HTTP layer verified it
  /// (never taken from the arguments); owner authorizations are bound to it.
  Future<ToolOutput> call(
    String name,
    Map<String, Object?> args, {
    Map<String, Object?> caller = const {},
  }) async {
    switch (name) {
      case 'get_project_status':
        return _status(args);
      case 'get_project_context':
        return _context(args);
      case 'get_agent_capabilities':
        return _agentCapabilities(args);
      case 'run_agent_task':
        return _run(args);
      case 'run_claude_task':
        return _run(args, claudeOnly: true);
      case 'get_task_result':
        return _result(args);
      case 'stop_claude_task':
        return _stop(args);
      case 'request_evidence_followup':
        return _evidenceFollowup(args, caller);
    }
    final c = control;
    if (c != null && ControlTools.names.contains(name)) {
      final result = await c.call(
        name,
        args,
        project: _project,
        execution: _findExecution,
        arg: _arg,
        caller: caller,
      );
      if (name == 'submit_assignment_decision' &&
          args['outcome'] == 'approve') {
        try {
          return await _run({
            'project': _project(args).id,
            'proposal_id': args['proposal_id'],
          });
        } on ToolError catch (e) {
          return ToolOutput(
            '${result.text}\nApproved and pending: ${e.message}',
            {
              ...result.structured,
              'launch_state': 'blocked',
              'launch_blocked_because': e.message,
            },
          );
        }
      }
      return result;
    }
    final r = review;
    if (r != null && ReviewTools.names.contains(name)) {
      return r.call(
        name,
        args,
        execution: _findExecution,
        project: _project,
        arg: _arg,
        caller: caller,
      );
    }
    throw ToolError('Unknown tool "$name".');
  }

  ProjectConfig _project(Map<String, Object?> args) {
    final id = args['project'];
    if (id == null) {
      if (config.activeProjects.length == 1) return config.activeProjects.single;
      throw ToolError('Specify "project": one of ${_ids.join(', ')}.');
    }
    if (id is! String) throw ToolError('"project" must be a string.');
    final p = config.activeProject(id);
    if (p == null) {
      throw ToolError('Unknown project "$id". Configured: ${_ids.join(', ')}.');
    }
    return p;
  }

  T? _arg<T>(Map<String, Object?> args, String key) {
    final v = args[key];
    if (v == null) return null;
    if (v is T) return v as T;
    if (T == int && v is num && v == v.roundToDouble()) return v.toInt() as T?;
    throw ToolError('"$key" has the wrong type.');
  }

  ToolOutput _status(Map<String, Object?> args) {
    final p = _project(args);
    final Map<String, Object?> d;
    try {
      d = describeStatus(
        StatusSnapshot.read(p),
        offset: _arg<int>(args, 'offset') ?? 0,
      );
    } on PathDeniedException catch (e) {
      throw ToolError(e.message);
    }
    final buf = StringBuffer('# ${p.name} — ${d['path']}\n\n');
    if (d['exists'] != true) {
      buf.writeln(d['note']);
    } else {
      buf
        ..writeln('- Last modified: ${d['last_modified']}')
        ..writeln('- Size: ${d['line_count']} lines, ${d['char_count']} chars')
        ..writeln(
          '- Latest entry: ${d['latest_entry_headline'] ?? '(none found)'}',
        );
      if (d['truncation_notice'] != null) {
        buf.writeln('- NOTE: ${d['truncation_notice']}');
      }
      final attention = d['attention_lines'] as List;
      if (attention.isNotEmpty) {
        buf.writeln('\n## Lines mentioning issues, evidence or next actions');
        for (final l in attention) {
          buf.writeln('- $l');
        }
        if (d['attention_lines_note'] != null) {
          buf.writeln('- ${d['attention_lines_note']}');
        }
      }
      buf
        ..writeln('\n## Full text${d['complete'] == true ? '' : ' (paged)'}\n')
        ..writeln(d['text']);
    }
    final structured = Map<String, Object?>.from(d)..remove('text');
    return ToolOutput(buf.toString(), {'project': p.id, ...structured});
  }

  Future<ToolOutput> _context(Map<String, Object?> args) async {
    final p = _project(args);
    final Map<String, Object?> d;
    try {
      d = await projectContext(
        p,
        executions.gitFor(p),
        section: _arg<String>(args, 'section'),
        file: _arg<String>(args, 'file'),
      );
    } on PathDeniedException catch (e) {
      throw ToolError(e.message);
    }
    final active = executions.activeFor(p.id);
    final defaults = executions.agents.settings.read(p);
    d['bridge'] = {
      'active_execution': active?.id,
      BridgeKeys.agentDefaults: defaults.toJson(),
      'recent_executions': [
        for (final e in executions.recent(p.id, limit: 5))
          '${e.id} (${e.agent}) ${e.state.name} ${e.createdAt.toIso8601String()}',
      ],
      'resumable_session':
          executions.lastSessionId(p.id, agent: defaults.agent) != null,
    };
    return ToolOutput(const JsonEncoder.withIndent('  ').convert(d), {
      'project': p.id,
    });
  }

  Future<ToolOutput> _agentCapabilities(Map<String, Object?> args) async {
    final p = _project(args);
    final info = await executions.agents.describeProject(p, includeAuth: true);
    return ToolOutput(
      '# Execution agent capabilities — ${p.name} (${p.id})\n\n'
      '${const JsonEncoder.withIndent('  ').convert(info)}',
      {'project': p.id, ...info},
    );
  }

  /// Only the authenticated local Monitor calls this after its explicit
  /// confirmation. MCP arguments cannot select this entry point. A task
  /// displayed as independent is never silently chained to newer work.
  Future<ToolOutput> runOwnerTask(Map<String, Object?> args) =>
      _run(args, ownerConfirmed: true);

  Future<ToolOutput> _run(
    Map<String, Object?> args, {
    bool ownerConfirmed = false,
    bool claudeOnly = false,
    Map<String, Object?>? evidenceFollowup,
  }) async {
    final p = _project(args);
    if (claudeOnly &&
        args[BridgeKeys.agent] != null &&
        args[BridgeKeys.agent] != AgentIds.claude) {
      throw ToolError(
        'run_claude_task is Claude-only; use run_agent_task to run "${args[BridgeKeys.agent]}". No task was started.',
      );
    }
    final proposalId = _arg<String>(args, 'proposal_id');
    Map<String, Object?>? proposalPlan;
    if (proposalId != null) {
      final automation = control?.control;
      if (automation == null) throw ToolError('Proposals are unavailable.');
      final saved = automation.proposalArguments(p.id, proposalId);
      final rawPlan = (automation.read(p.id)['planned'] as Map?)
          ?.cast<String, Object?>();
      if (rawPlan != null && rawPlan['proposal_id'] == proposalId) {
        proposalPlan = rawPlan;
      }
      final frozenAgent =
          (proposalPlan?[BridgeKeys.agent] as String?) ??
          (saved[BridgeKeys.agent] as String?) ??
          AgentIds.claude;
      if (claudeOnly && frozenAgent != AgentIds.claude) {
        throw ToolError(
          'run_claude_task is Claude-only, and proposal "$proposalId" freezes agent "$frozenAgent". Use run_agent_task instead. No task was started.',
        );
      }
      final waitSeconds = args['wait_seconds'];
      for (final entry in args.entries) {
        if (entry.key == 'wait_seconds') continue;
        if (entry.key == BridgeKeys.agent && proposalPlan != null) {
          if (entry.value != frozenAgent) {
            throw ToolError(
              'A proposal launch cannot override "agent"; propose the edited assignment again.',
            );
          }
          continue;
        }
        if (entry.key == BridgeKeys.model && proposalPlan != null) {
          if (entry.value != proposalPlan[BridgeKeys.model]) {
            throw ToolError(
              'A proposal launch cannot override "model"; propose the edited assignment again.',
            );
          }
          continue;
        }
        if (entry.key == BridgeKeys.effort && proposalPlan != null) {
          if (entry.value != proposalPlan[BridgeKeys.effort]) {
            throw ToolError(
              'A proposal launch cannot override "effort"; propose the edited assignment again.',
            );
          }
          continue;
        }
        if (jsonEncode(saved[entry.key]) != jsonEncode(entry.value)) {
          throw ToolError(
            'A proposal launch cannot override "${entry.key}"; propose the edited assignment again.',
          );
        }
      }
      args = {
        ...saved,
        'wait_seconds': ?waitSeconds,
      };
    }
    final resolvedAgent = executions.agents.resolve(
      p,
      agentOverride: claudeOnly
          ? AgentIds.claude
          : (_arg<String>(args, BridgeKeys.agent) ??
                (proposalPlan?[BridgeKeys.agent] as String?)),
      modelOverride:
          _arg<String>(args, BridgeKeys.model) ??
          (proposalPlan?[BridgeKeys.model] as String?),
      effortOverride:
          _arg<String>(args, BridgeKeys.effort) ??
          (proposalPlan?[BridgeKeys.effort] as String?),
    );
    final adapter = executions.agents.adapterFor(resolvedAgent.agent);
    await adapter.validateSelection(
      p,
      model: resolvedAgent.model,
      effort: resolvedAgent.effort,
    );
    // Subscription/local-auth preflight: refuse before creating anything.
    final auth = await executions.preflight(
      p.id,
      agent: resolvedAgent.agent,
      model: resolvedAgent.model,
      effort: resolvedAgent.effort,
    );
    if (!auth.ok) {
      throw ToolError(
        'Refused: ${adapter.displayName} preflight check failed. '
        '${auth.reason} No task was started.',
        data: {'subscription_check': auth.toJson()},
      );
    }
    final assignment = _arg<String>(args, 'assignment');
    if (assignment == null || assignment.trim().length < 20) {
      throw ToolError('"assignment" is required (at least 20 characters).');
    }
    if (p.governance == Governance.simple) {
      return _runSimple(p, args, assignment, adapter: adapter, agent: resolvedAgent, claudeOnly: claudeOnly);
    }
    final targetProblem = assignmentTargetProblem(assignment, p);
    if (targetProblem != null) throw ToolError(targetProblem);
    final kind = _arg<String>(args, 'continuation_kind') ?? 'next';
    if (kind != 'next' && kind != 'correction') {
      throw ToolError('"continuation_kind" must be "next" or "correction".');
    }
    final correctionReason = _arg<String>(args, 'correction_reason')?.trim();
    if (kind == 'correction' &&
        (correctionReason == null || correctionReason.length < 20)) {
      throw ToolError(
        'A corrective cycle needs "correction_reason": the verified failures '
        'it addresses (at least 20 characters). No task was started.',
      );
    }
    final protectedExcluded =
        _arg<bool>(args, 'protected_operations_excluded') ?? false;
    // What a continuation inherits from its predecessor (gathered here,
    // before the synchronous launch section, since it may read evidence).
    final followsId = _arg<String>(args, 'follows_execution_id');
    final named = followsId == null ? null : executions.get(followsId);
    if (named != null && named.projectId != p.id) {
      throw ToolError(
        'follows_execution_id "$followsId" belongs to project '
        '"${named.projectId}", not "${p.id}". No task was started.',
      );
    }
    final predecessor =
        named ?? autonomy?.head(p.id) ?? lineageHead(executions, p.id);
    final inherited = predecessor == null || isActive(predecessor.state)
        ? null
        : await review?.service.continuationEvidence(predecessor);
    // Everything below is synchronous up to executions.start, so a Stop or
    // Pause recorded meanwhile cannot interleave with this launch, and of
    // concurrent launches after one predecessor exactly one starts.
    final automation = control?.control;
    final promptSha = sha256Hex(assignment.trim());
    // What the assignment declares about its protected operations and the
    // unresolved decisions. Launching the planned assignment's exact text
    // keeps the plan's declaration: the launch may add to it, never weaken
    // it (a conflict is refused).
    final control0 = automation?.read(p.id) ?? const {};
    final planned = (control0['planned'] as Map?) ?? const {};
    final planScope =
        ((control0['plan_scopes'] as Map?) ?? const {})[promptSha] ??
        (planned['sha256'] == promptSha ? planned['scope'] : null);
    final declared = AssignmentScope.fromJson(args, promptSha: promptSha)!;
    final AssignmentScope scope;
    try {
      scope = planScope != null
          ? AssignmentScope.merge(
              AssignmentScope.fromJson(planScope, promptSha: promptSha)!,
              declared,
            )
          : declared;
    } on ArgumentError catch (err) {
      throw ToolError('${err.message}');
    }
    final requested = _arg<String>(args, 'follows_execution_id');
    final existing = requested == null
        ? null
        : executions
              .recent(p.id, limit: null)
              .where(
                (x) =>
                    x.followsExecutionId == requested &&
                    occupiesSuccessorSlot(x),
              )
              .firstOrNull;
    if (existing != null) {
      // One successor per predecessor. The same request again (a retry, a
      // repeated event) gets that successor back; a different assignment
      // is refused.
      if (existing.promptSha256 == promptSha) {
        return ToolOutput(
          'The successor of $requested already exists: ${existing.id} '
          '(${existing.lifecycle}). This repeated request started nothing '
          'new; call get_task_result with execution_id="${existing.id}".',
          {
            'execution_id': existing.id,
            'project': p.id,
            'state': existing.state.name,
            'already_started': true,
          },
        );
      }
      throw ToolError(
        'The next cycle after $requested was already started as '
        '${existing.id} (${existing.lifecycle}); one successor per '
        'predecessor. No new task was started.',
        data: {'existing_execution_id': existing.id},
      );
    }
    final gate = automation?.blocker(p.id);
    if (gate != null) {
      throw ToolError('$gate No task was started.');
    }
    final isApprovedProposal =
        (proposalPlan?['approval'] as Map?)?['state'] == 'approved';
    final allowRepeat =
        (_arg<bool>(args, 'allow_repeat') ?? false) || isApprovedProposal;
    if (!allowRepeat && (automation?.wasCancelled(p.id, promptSha) ?? false)) {
      throw ToolError(
        'This exact assignment was cancelled by the owner (Stop Execution). It '
        'is never restarted automatically; recovery needs their explicit '
        'authorization (authorize_cancelled_execution_recovery), or resubmit '
        'with allow_repeat=true after they ask. No task was started.',
      );
    }
    final objective = _arg<String>(args, 'objective')?.trim();
    final acceptance = _arg<String>(args, 'acceptance_criteria')?.trim();
    // Validated before anything starts; registered right after launch.
    final milestones = args['milestones'] == null
        ? null
        : normalizeMilestones(args['milestones']);
    var follows = _arg<String>(args, 'follows_execution_id');
    // An approved batch (if the user created one) limits further cycles,
    // unless the batch is already exhausted and the owner explicitly approved
    // this post-batch launch.
    final rawBatch = batches?.active(p.id);
    if (rawBatch != null && rawBatch.cycles.length >= rawBatch.maxCycles) {
      batches!.blocker(rawBatch);
    }
    final batch =
        rawBatch != null &&
            (rawBatch.status == 'complete' ||
                rawBatch.cycles.length >= rawBatch.maxCycles) &&
            (isApprovedProposal || ownerConfirmed)
        ? null
        : rawBatch;
    // Persistent autonomy applies when no bounded batch is active (a batch
    // keeps its own rules).
    if (ownerConfirmed &&
        follows == null &&
        batch != null &&
        batch.cycles.isNotEmpty) {
      throw ToolError(
        'An approved batch is active; select its exact reviewed predecessor instead of an independent task.',
      );
    }
    final auto =
        batch == null &&
        (autonomy?.enabled(p.id) ?? false) &&
        !(ownerConfirmed && follows == null);
    if ((batch != null || auto) &&
        (objective == null ||
            objective.isEmpty ||
            acceptance == null ||
            acceptance.isEmpty ||
            _arg<bool>(args, 'shown_to_user') != true)) {
      throw ToolError(
        'Under ${auto ? 'persistent autonomous development' : 'an approved batch'} every assignment must be visible: show the '
        'user the complete assignment, its objective and acceptance '
        'criteria, then call again with objective, acceptance_criteria and '
        'shown_to_user=true. No task was started.',
      );
    }
    if (batch != null && batch.cycles.isNotEmpty) {
      final last = batch.cycles.last;
      if (follows != null && follows != last) {
        throw ToolError(
          'Inside the approved batch the next cycle must follow its latest '
          'cycle $last, not $follows. No task was started.',
        );
      }
      follows = last;
    }
    if (follows == null && !ownerConfirmed) {
      // Chain to the latest finished execution that actually ran when nothing
      // follows it yet (an abandoned launch never becomes the predecessor).
      final latest = autonomy?.head(p.id) ?? lineageHead(executions, p.id);
      if (latest != null && occupyingSuccessor(executions, latest) == null) {
        follows = latest.id;
      }
    }
    // The shared continuation decision: get_pending_handoff, the proposal's
    // eligibility and the monitor report exactly this check.
    final policy = ContinuationPolicy(
      executions,
      automation: automation,
      batches: batches,
      autonomy: autonomy,
      recordOf: (e) => review?.service.completions?.read(e),
    );
    final prev = follows == null ? null : executions.get(follows);
    // A saved evidence follow-up is verification-only when this exact assignment is the one the Bridge wrote and
    // recorded for it and it follows the plan's recorded predecessor.
    final verificationOnly = evidenceFollowup != null &&
        kind == 'next' &&
        () {
          final original = executions.get('${evidenceFollowup['original_execution_id']}');
          final plan = original == null || original.projectId != p.id
              ? null
              : readEvidenceFollowups(original).where((x) => x['id'] == evidenceFollowup['id']).firstOrNull;
          return plan != null &&
              plan['assignment_sha256'] == promptSha &&
              plan['follows_execution_id'] == follows;
        }();
    automation?.checkProposalLaunch(
      p.id,
      {
        ...args,
        if (claudeOnly) BridgeKeys.agent: AgentIds.claude,
      },
      follows,
      autonomous: auto || batch != null,
      verificationOnly: verificationOnly,
    );
    if (!auto && batch == null && prev != null) {
      final cont = policy.evaluate(p.id);
      final isApprovedRedirection =
          proposalPlan != null &&
          (proposalPlan['approval'] as Map?)?['state'] == 'approved' &&
          kind == proposalPlan['continuation_kind'];
      if (cont?.predecessor.id != follows ||
          cont?.reviewed != true ||
          (cont?.kind != kind && !isApprovedRedirection)) {
        throw ToolError(
          'A manual successor requires the latest finalized independent review and matching continuation kind.',
        );
      }
    }
    if (auto) {
      final block = policy
          .launchBlock(
            p.id,
            follows: follows,
            kind: kind,
            protectedExcluded: protectedExcluded,
            persist: true,
            scope: scope,
          )
          .block;
      final why =
          block?.reason ??
          (kind == 'correction' && prev != null && !allowRepeat
              ? autonomy!.repeatsIneffective(prev, promptSha)
              : null);
      if (why != null) {
        autonomy!.decide(p.id, 'blocked', reason: why);
        throw ToolError(
          'Refused by the persistent autonomous-development rules: $why. No '
          'task was started. Tell the user what is needed; protected '
          'operations always need their separate authorization.',
          data: {
            'blocked_by': block?.code ?? 'repeated_assignment',
            'continuation': policy.evaluate(p.id)?.toJson(),
            'autonomy': autonomy!.status(p.id),
          },
        );
      }
    }
    if (!auto && batch == null) {
      // An ordinary assignment passes the same owner-authorization check.
      final blocked =
          (ownerConfirmed && follows == null
                  ? autonomy?.scopeBlock(
                      p.id,
                      scope.at(follows: null, kind: kind),
                    )
                  : policy
                        .launchBlock(
                          p.id,
                          follows: follows,
                          kind: kind,
                          scope: scope,
                        )
                        .block)
              ?.reason;
      if (blocked != null) {
        throw ToolError(
          'Refused by the owner-authorization rules: $blocked. No task was '
          'started.',
        );
      }
    }
    if (batch != null) {
      final blocked = policy
          .launchBlock(
            p.id,
            follows: follows,
            kind: kind,
            persist: true,
            scope: scope,
          )
          .block
          ?.reason;
      if (blocked != null) {
        throw ToolError(
          'Refused by the approved batch for ${p.id}: $blocked No task was '
          'started. ${batch.status == 'active' ? '' : 'The user can end the batch with ./bridge batch end --project ${p.id}.'}',
          data: {'batch': batches!.describe(batch)},
        );
      }
    }
    Map<String, Object?>? continuation;
    // The owner authorization this run uses and the unresolved decisions
    // it stays clear of (named in Claude Code's prompt as excluded).
    // Every mode: the shared check above already accepted it.
    final cover = autonomy?.authorizations.cover(
      p.id,
      scope.at(follows: follows, kind: kind),
    );
    final excluded = [
      for (final d
          in autonomy?.decisions?.open(p.id) ?? const <Map<String, Object?>>[])
        {'id': d['id'], 'kind': d['kind'], 'operation': d['operation']},
    ];
    if ((follows != null &&
            (auto ||
                batch != null ||
                kind == 'correction' ||
                planned['proposal_id'] != null)) ||
        cover?.authorization != null ||
        excluded.isNotEmpty ||
        evidenceFollowup != null) {
      final pred = follows == null ? null : executions.get(follows);
      final rec = pred == null ? null : review?.service.completions?.read(pred);
      final same = follows == predecessor?.id;
      final denied = same
          ? (inherited?['denied_commands'] as List?) ?? const []
          : const [];
      continuation = {
        'kind': kind,
        'hypothesis_id': ?_arg<String>(args, 'hypothesis_id'),
        'development_effort': ?(auto
            ? autonomy?.read(p.id)['development_effort']
            : null),
        if (planned['is_redirection'] == true) 'is_redirection': true,
        if (planned['proposal_id'] != null &&
            (args['proposal_id'] != null ||
                (planned['sha256'] == promptSha &&
                    planned['follows_execution_id'] == follows &&
                    (planned['continuation_mode'] == 'autonomous' ||
                        (planned['approval'] as Map?)?['state'] ==
                            'approved'))))
          'proposal': {
            'id': planned['proposal_id'],
            'branch': planned['branch'],
            'evaluation': ?planned['evaluation'],
            'review_at': planned['review_at'],
            'review_evidence_identity':
                planned['review_evidence_identity'] ??
                Execution.reviewEvidenceIdentity(rec ?? const {}),
            'workspace': planned['workspace'],
            if (planned['is_redirection'] == true) 'is_redirection': true,
            if (planned['continuation_kind'] != null)
              BridgeKeys.continuationKind: planned['continuation_kind'],
            BridgeKeys.agent:
                (planned[BridgeKeys.agent] as String?) ?? AgentIds.claude,
            BridgeKeys.model: planned[BridgeKeys.model],
            BridgeKeys.effort: planned[BridgeKeys.effort],
            if (planned['agent_override'] != null)
              'agent_override': planned['agent_override'],
            if (planned['model_override'] != null)
              'model_override': planned['model_override'],
            if (planned['effort_override'] != null)
              'effort_override': planned['effort_override'],
          },
        'predecessor': follows,
        'predecessor_review': rec?['review'],
        // The evidence follow-up this verification-only run was launched for (request_evidence_followup).
        'evidence_followup': ?evidenceFollowup,
        'unresolved_items': same ? (inherited?['unresolved_items']) : null,
        'open_issues': (rec?['review'] as Map?)?['open_issues'],
        if (protectedExcluded && denied.isNotEmpty)
          'excluded_denied_commands': denied,
        'reason': ?correctionReason,
        // The owner's recovery authorization this successor uses, when it
        // follows an execution they cancelled.
        'owner_recovery': ?(prev?.state == ExecutionState.cancelled
            ? autonomy?.recoveries.forExecution(prev!)
            : null),
        'tests_to_rerun': ?_arg<String>(args, 'tests_to_rerun'),
        'scope': scope.toJson(),
        if (cover?.authorization case final a?)
          'owner_authorization': {
            'id': a['id'],
            'operations': a['operations'],
            'scope': a['scope'],
            'target': a['target'],
            'via': cover?.via,
            'granted_at': a['granted_at'],
            'origin': a['origin'],
          },
        if (excluded.isNotEmpty) 'excluded_decisions': excluded,
        if (pred != null &&
            (autonomy?.decisions?.recordedChoices(pred) ?? const []).isNotEmpty)
          'recorded_owner_choices': autonomy!.decisions!.recordedChoices(pred),
        'recorded_at': DateTime.now().toUtc().toIso8601String(),
      };
    }
    // Explicit milestone identity: this call's arguments, else the planned
    // assignment with the same text. A correction counts its attempt within
    // the milestone it corrects; nothing is numbered by execution count.
    final plan = automation?.read(p.id)['planned'] as Map?;
    final samePlan = plan != null && plan['sha256'] == promptSha;
    final msNumber =
        _arg<int>(args, 'milestone_number') ??
        (samePlan ? plan['milestone_number'] as int? : null);
    final msName =
        _arg<String>(args, 'milestone_name')?.trim() ??
        (samePlan ? plan['milestone_name'] as String? : null);
    final attempt = kind == 'correction' && prev != null
        ? (MilestoneIdentity.of(
                    prev,
                    executions.get,
                    noun: p.milestoneNoun,
                    legacyPattern: p.legacyMilestonePattern,
                  ).correctionAttempt ??
                  0) +
              1
        : null;
    final e = executions.start(
      p.id,
      assignment,
      agent: resolvedAgent.agent,
      requestedModel: resolvedAgent.model,
      effort: resolvedAgent.effort,
      milestoneNumber: msNumber,
      milestoneName: msName == null || msName.isEmpty ? null : msName,
      correctionAttempt: attempt,
      sessionMode: _arg<String>(args, 'session') ?? 'continue',
      allowRepeat: allowRepeat,
      maxMinutes:
          batch?.cycleMinutes ??
          (auto ? autonomy!.read(p.id)['max_task_minutes'] as int? : null),
      launchAuthority: batch != null
          ? 'batch'
          : !auto
          ? 'manual'
          : kind == 'correction'
          ? 'autonomous_correction'
          : 'autonomous',
      continuation: continuation,
      follows: follows,
      objective: objective,
      confirmedBranch: ownerConfirmed
          ? _arg<String>(args, '_confirmed_branch')
          : null,
      acceptanceCriteria: acceptance,
      batchCycle: batch == null
          ? null
          : '${batch.cycles.length + 1} of ${batch.maxCycles}',
    );
    try {
      MilestoneStore.register(
        e,
        milestones ?? deriveMilestones(assignment, p.statusFile),
        source: milestones == null
            ? 'derived at launch'
            : 'registered by ChatGPT',
        by: claudeOnly ? 'run_claude_task' : 'run_agent_task',
      );
    } catch (err) {
      log('Milestones for ${e.id} were not registered: $err');
    }
    if (batch != null) batches!.addCycle(batch, e.id);
    if (auto) {
      autonomy!.decide(
        p.id,
        kind == 'correction' ? 'correction_started' : 'continued',
        execution: e.id,
        reason: kind == 'correction' ? 'corrects $follows' : null,
      );
    }
    // The authorization's lineage: its first execution (the approved plan)
    // or a correction of work launched under it.
    if (cover?.authorization case final a? when cover?.via != null) {
      autonomy!.authorizations.recordUse(
        p.id,
        '${a['id']}',
        executionId: e.id,
        follows: follows,
        via: cover!.via!,
      );
    }
    automation?.noteLaunch(p.id, e);
    final resumable =
        e.sessionMode == 'continue' &&
        executions.lastSessionId(p.id, agent: e.agent) != null;
    final permMode = e.agent == AgentIds.agy
        ? p.agy.permissionMode
        : p.claude.permissionMode;
    final maxMins = e.agent == AgentIds.agy
        ? p.agy.maxDurationMinutes
        : p.claude.maxDurationMinutes;
    final text =
        '''
Started ${adapter.displayName} execution ${e.id} for ${p.name} (${p.id}).
- Agent: ${e.agent} (requested model: ${e.requestedModel ?? '-'}${e.effort != null ? ', effort: ${e.effort}' : ''})
- State: ${e.state.name}
- Session: ${resumable ? 'continuing the previous bridge session' : 'new session'}
- Time limit: $maxMins minutes; permission mode: $permMode
${adapter.displayName} is working now; substantial tasks usually take many minutes.
Call get_task_result with execution_id="${e.id}" (optionally wait_seconds up to 100) to check progress and retrieve the verified result.${batch == null ? '' : '\nApproved batch: cycle ${batch.cycles.length} of ${batch.maxCycles} (limit ${e.deadlineMinutes} min).'}
The complete assignment (${e.promptChars} characters) is recorded by the bridge: get_current_prompt or the dashboard shows it. The user can pause or stop at any time (pause_automation / stop_automation).''';
    return ToolOutput(text, {
      'execution_id': e.id,
      'project': p.id,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: e.reportedModel ?? AgentIds.unverifiedModel,
      if (e.effort != null) BridgeKeys.effort: e.effort,
      'state': e.state.name,
      'session': resumable ? 'continue' : 'new',
    });
  }

  /// Simple governance (`governance: "simple"`): the launch starts when, and only when, automation is not paused or
  /// stopped, the project has no active task, max_concurrent_tasks allows it, the subscription check passed (done by
  /// the caller) and the deny list applies (Claude Code's settings); the 30-minute identical-repeat check stays
  /// (allow_repeat overrides). Reviews, proposals, hypotheses, lineage, authorizations, owner
  /// decisions, batches and evidence holds are not consulted. follows_execution_id is recorded when given.
  Future<ToolOutput> _runSimple(
    ProjectConfig p,
    Map<String, Object?> args,
    String assignment, {
    required AgentAdapter adapter,
    required ResolvedAgentConfig agent,
    required bool claudeOnly,
  }) async {
    final automation = control?.control;
    final gate = automation?.blocker(p.id);
    if (gate != null) throw ToolError('$gate No task was started.');
    final objective = _arg<String>(args, 'objective')?.trim();
    final acceptance = _arg<String>(args, 'acceptance_criteria')?.trim();
    final e = executions.start(
      p.id,
      assignment,
      agent: agent.agent,
      requestedModel: agent.model,
      effort: agent.effort,
      sessionMode: _arg<String>(args, 'session') ?? 'continue',
      allowRepeat: _arg<bool>(args, 'allow_repeat') ?? false,
      follows: _arg<String>(args, 'follows_execution_id'),
      objective: objective == null || objective.isEmpty ? null : objective,
      acceptanceCriteria: acceptance == null || acceptance.isEmpty ? null : acceptance,
      launchAuthority: 'simple',
      simpleGovernance: true,
    );
    automation?.noteLaunch(p.id, e);
    final text =
        '''
Started ${adapter.displayName} execution ${e.id} for ${p.name} (${p.id}) under simple governance.
- Agent: ${e.agent} (requested model: ${e.requestedModel ?? '-'}${e.effort != null ? ', effort: ${e.effort}' : ''})
- State: ${e.state.name}
Call get_task_result with execution_id="${e.id}" (optionally wait_seconds up to 100) to check progress and retrieve the verified result.''';
    return ToolOutput(text, {
      'execution_id': e.id,
      'project': p.id,
      'governance': 'simple',
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: e.reportedModel ?? AgentIds.unverifiedModel,
      if (e.effort != null) BridgeKeys.effort: e.effort,
      'state': e.state.name,
      'follows_execution_id': ?e.followsExecutionId,
      'run_by': claudeOnly ? 'run_claude_task' : 'run_agent_task',
    });
  }

  static final _followupId = RegExp(r'^[A-Za-z0-9._:-]{8,80}$');

  /// request_evidence_followup: plans (and with apply, launches through [_run]) a verification-only assignment for the
  /// selected open evidence items of a finished, reviewed execution. See evidence_followup.dart.
  ///
  /// Retrying a saved plan that cannot start records the exact refusal on the plan (shown by the Monitor) and answers
  /// launch_state=blocked; the plan is kept for the next retry.
  Future<ToolOutput> _evidenceFollowup(
    Map<String, Object?> args,
    Map<String, Object?> caller,
  ) async {
    try {
      return await _evidenceFollowupBody(args, caller);
    } on ToolError catch (err) {
      final id = _arg<String>(args, 'followup_id')?.trim();
      final e = executions.get(_arg<String>(args, 'execution_id') ?? '');
      if (e == null || id == null) rethrow;
      final plan = readEvidenceFollowups(e).where((x) => x['id'] == id).firstOrNull;
      List<String>? requested;
      if (args['items'] is List) {
        requested = [for (final x in args['items'] as List) '$x'.trim()];
        requested.sort();
      }
      final saved = plan == null ? null : [...((plan['requested_items'] ?? plan['items']) as List).cast<String>()];
      saved?.sort();
      final launched = executions
          .recent(e.projectId, limit: null)
          .any((x) => followupLinkOf(e, x)?['id'] == id && occupiesSuccessorSlot(x));
      if (caller['authenticated'] != true ||
          _arg<bool>(args, 'apply') != true ||
          plan == null ||
          launched ||
          (args['project'] != null && args['project'] != e.projectId) ||
          (requested != null && jsonEncode(requested) != jsonEncode(saved))) {
        rethrow;
      }
      recordFollowupLaunch(e, id, {
        'at': DateTime.now().toUtc().toIso8601String(),
        'outcome': 'refused',
        'reason': err.message,
        'caller': caller,
      });
      return ToolOutput(
        'Evidence follow-up $id for ${e.id} is saved but cannot start: ${err.message} Repeat the same followup_id to retry once the gate permits it.',
        {
          'execution_id': e.id,
          'followup_id': id,
          'followup': readEvidenceFollowups(e).firstWhere((x) => x['id'] == id),
          'launch_state': 'blocked',
          'launch_blocked_because': err.message,
        },
      );
    }
  }

  Future<ToolOutput> _evidenceFollowupBody(
    Map<String, Object?> args,
    Map<String, Object?> caller,
  ) async {
    if (caller['authenticated'] != true || args.containsKey('review_token')) {
      throw ToolError(
        'Evidence follow-ups need an authenticated caller (ChatGPT over OAuth, or the local CLI) and never use a review token. Nothing was planned.',
      );
    }
    final service = review?.service;
    final store = service?.completions;
    if (service == null || store == null) {
      throw ToolError('Review tracking is unavailable. Nothing was planned.');
    }
    final e = _findExecution({
      ...args,
      'execution_id': _arg<String>(args, 'execution_id') ?? '',
    });
    final p = config.project(e.projectId)!;
    if (isActive(e.state) || !isFinishedWork(e)) {
      throw ToolError('${e.id} has not finished; only a finished execution gets an evidence follow-up. Nothing was planned.');
    }
    if (ReviewClaims(config.stateDir).read(e.id)['state'] != 'reviewed') {
      throw ToolError('${e.id} needs its independent review recorded first. Nothing was planned.');
    }
    final reviewAt = (store.read(e)?['review'] as Map?)?['at'];
    final apply = _arg<bool>(args, 'apply') ?? false;
    final followupId = _arg<String>(args, 'followup_id')?.trim();
    if (followupId != null && !_followupId.hasMatch(followupId)) {
      throw ToolError('followup_id must be 8-80 characters: letters, digits, . _ : -. Nothing was planned.');
    }
    if (apply && followupId == null) {
      throw ToolError('apply=true needs a followup_id (your idempotency key). Nothing was planned.');
    }
    final plans = readEvidenceFollowups(e);
    final prior = plans.where((x) => x['id'] == followupId).firstOrNull;
    Execution? launchedFor(String id) => executions
        .recent(e.projectId, limit: null)
        .where((x) => followupLinkOf(e, x)?['id'] == id && occupiesSuccessorSlot(x))
        .firstOrNull;
    final requested = args['items'] is List
        ? [for (final x in args['items'] as List) '$x'.trim()]
        : null;
    if (prior != null) {
      if (requested != null && jsonEncode([...requested]..sort()) != jsonEncode([...((prior['requested_items'] ?? prior['items']) as List).cast<String>()]..sort())) {
        throw ToolError('followup_id $followupId names a different request (items ${(prior['items'] as List).join(', ')}). Nothing was changed.');
      }
      final run = launchedFor(followupId!);
      if (run != null) {
        return ToolOutput(
          'Evidence follow-up $followupId already started as ${run.id} (${run.lifecycle}). Nothing new was started.',
          {
            'execution_id': e.id,
            'followup': prior,
            'verification_execution_id': run.id,
            'state': run.state.name,
            'already_started': true,
          },
        );
      }
    }
    // The verification chain: every run after [e] must be one of its verification runs, the last one finished and the
    // project's latest work; anything else means the project moved on.
    final chain = verificationRuns(executions, e, reviewAt);
    if (chain.beyond != null) {
      throw ToolError('The project moved on: ${chain.beyond!.id} follows ${chain.runs.lastOrNull?.id ?? e.id} and is not a verification run of ${e.id}. Nothing was planned.');
    }
    final head = chain.runs.lastOrNull ?? e;
    if (executions.activeFor(p.id) case final active?) {
      throw ToolError('${active.id} is ${active.lifecycle} in ${p.id}; plan the next follow-up after it finishes. Nothing was planned.');
    }
    if (lineageHead(executions, p.id)?.id != head.id) {
      throw ToolError('${e.id}\'s verification chain ends at ${head.id}, which is not the latest work of ${p.id}. Nothing was planned.');
    }
    final pending = [
      for (final x in plans)
        if (x['id'] != followupId && launchedFor('${x['id']}') == null) '${x['id']}',
    ];
    if (prior == null && pending.isNotEmpty) {
      throw ToolError('Evidence follow-up ${pending.first} of ${e.id} is planned but not launched; retry it with its followup_id instead of planning another. Nothing was planned.');
    }
    if (prior != null && prior['follows_execution_id'] != head.id) {
      throw ToolError('Evidence follow-up $followupId was planned after ${prior['follows_execution_id']}, but the chain now ends at ${head.id}; plan a new follow-up. Nothing was changed.');
    }
    // The open items now (recorded verifications already applied) and the exact commands to re-run.
    final facts = await service.completionFacts(e, recordTesting: false);
    final open = [
      ...{
        for (final b in (((facts['verification'] as Map?)?['blockers'] as List?) ?? const []).whereType<Map>())
          '${b['evidence_id']}${b['step'] == null ? '' : '/${b['step']}'}',
      },
    ];
    final items = prior != null
        ? ((prior['requested_items'] ?? prior['items']) as List).cast<String>()
        : (requested ?? open);
    if (items.isEmpty) {
      throw ToolError('${e.id} has no open evidence items. Nothing was planned.');
    }
    final commands = await service.monitor.openItemCommands(e, items);
    final refused = [
      for (final i in items)
        if (!open.contains(i))
          '$i is not an open evidence item of ${e.id} (open: ${open.isEmpty ? 'none' : open.join(', ')})'
        else if (commands[i]!.problem != null)
          '$i: ${commands[i]!.problem}',
    ];
    if (refused.isNotEmpty) {
      throw ToolError('No follow-up was planned: ${refused.join('; ')}.', data: {'open_items': open});
    }
    final attempt = chain.runs.length + 1;
    // An item whose command no re-run could verify is reported, not planned: launching work for it would prove nothing.
    final plannable = [
      for (final i in items)
        (item: i, command: commands[i]!.command!, plan: plainRerunCommands(commands[i]!.command!, p.path)),
    ];
    // A failed shell-plus-inline-script diagnostic whose script crashed in its own code is planned as a corrected
    // standalone check of that script (verified against the same inputs), not as a re-run.
    // Re-running the same crashed script on the same inputs would crash again, so shell commands followed by such a script
    // are always planned as a corrected check.
    ScriptDiagnostic? corrected(String item) => commands[item]!.diagnostic?.head.isNotEmpty == true ? commands[item]!.diagnostic : null;
    final notPlanned = [
      for (final x in plannable)
        if (x.plan.problem != null && corrected(x.item) == null) {'item': x.item, 'reason': x.plan.problem},
    ];
    final rerun = [
      for (final x in plannable)
        if (corrected(x.item) case final d?)
          (item: x.item, command: x.command, rerun: const <String>[], correct: d)
        else if (x.plan.problem == null)
          (item: x.item, command: x.command, rerun: x.plan.commands, correct: null),
    ];
    if (rerun.isEmpty) {
      throw ToolError(
        'No follow-up was planned: no selected item can be verified by a re-run. ${[for (final x in notPlanned) '${x['item']}: ${x['reason']}'].join(' ')}',
        data: {'not_planned': notPlanned},
      );
    }
    if (prior != null && jsonEncode([for (final r in rerun) r.item]) != jsonEncode(prior['items'])) {
      throw ToolError('Evidence follow-up $followupId can no longer re-run the same items (${(prior['items'] as List).join(', ')}); plan a new follow-up. Nothing was changed.');
    }
    final id = followupId ?? 'preview';
    final assignment = prior?['assignment'] as String? ??
        followupAssignment(original: e, followupId: id, attempt: attempt, root: p.path, items: rerun);
    final previous = [
      for (final r in chain.runs)
        {'execution_id': r.id, 'state': r.state.name, 'followup_id': ?followupLinkOf(e, r)?['id']},
    ];
    final body = <String, Object?>{
      'execution_id': e.id,
      'project': p.id,
      'followup_id': followupId,
      'attempt': attempt,
      'follows_execution_id': head.id,
      'items': [
        for (final r in rerun)
          {
            'item': r.item,
            'original_command': r.command,
            'rerun': r.rerun,
            if (r.correct case final d?) ...{'verify_by': 'corrected_standalone_check', 'inputs': d.inputs},
          },
      ],
      'not_planned': notPlanned,
      'previous_attempts': previous,
      'assignment': assignment,
    };
    if (!apply) {
      return ToolOutput(
        'Evidence follow-up preview for ${e.id}: ${rerun.length} item(s) planned${notPlanned.isEmpty ? '' : ', ${notPlanned.length} not plannable'}, attempt $attempt after ${head.id}. Nothing was recorded or launched.',
        {...body, 'launch_state': 'not_launched'},
      );
    }
    final stored = appendEvidenceFollowupOnce(e, {
      'id': followupId,
      'kind': 'evidence_followup',
      'original_execution_id': e.id,
      'project_id': p.id,
      'review_at': reviewAt,
      'items': [for (final r in rerun) r.item],
      'requested_items': items,
      'not_planned': notPlanned,
      'commands': {for (final r in rerun) r.item: r.correct == null ? r.rerun : ['corrected standalone check of the inline script reading ${r.correct!.inputs.join(', ')}']},
      'attempt': attempt,
      'follows_execution_id': head.id,
      'assignment': assignment,
      'assignment_sha256': sha256Hex(assignment.trim()),
      'planned_at': DateTime.now().toUtc().toIso8601String(),
      'caller': caller,
    }).plan;
    final link = {
      'id': followupId,
      'original_execution_id': e.id,
      'review_at': reviewAt,
      'items': stored['items'],
      'attempt': stored['attempt'],
    };
    try {
      final out = await _run(
        {
          'project': p.id,
          'assignment': stored['assignment'],
          'follows_execution_id': head.id,
          'objective': 'Evidence-only verification of ${(stored['items'] as List).join(', ')} for ${e.id} (follow-up $followupId)',
          'acceptance_criteria': 'Each listed command is re-run exactly as written, as its own call, with its exit code and output retained; no file changes.',
          'shown_to_user': _arg<bool>(args, 'shown_to_user') ?? false,
          'continuation_kind': 'next',
          'session': 'new',
        },
        claudeOnly: true,
        evidenceFollowup: link,
      );
      final runId = out.structured['execution_id'] as String?;
      recordFollowupLaunch(e, followupId!, {
        'at': DateTime.now().toUtc().toIso8601String(),
        'outcome': 'launched',
        'execution_id': runId,
        'caller': caller,
      });
      return ToolOutput(
        'Evidence follow-up $followupId for ${e.id} started as $runId. When it finishes, reconcile_execution_evidence verifies each re-run against its original item.',
        {...body, 'followup': stored, 'verification_execution_id': runId, 'launch_state': 'launched'},
      );
    } on ToolError catch (err) {
      recordFollowupLaunch(e, followupId!, {
        'at': DateTime.now().toUtc().toIso8601String(),
        'outcome': 'refused',
        'reason': err.message,
        'caller': caller,
      });
      return ToolOutput(
        'Evidence follow-up $followupId for ${e.id} is planned but was not launched: ${err.message} Repeat the same followup_id to retry once the gate permits it.',
        {
          ...body,
          'followup': readEvidenceFollowups(e).firstWhere((x) => x['id'] == followupId),
          'launch_state': 'blocked',
          'launch_blocked_because': err.message,
        },
      );
    }
  }

  Execution _findExecution(
    Map<String, Object?> args, {
    bool activeOnly = false,
  }) {
    final id = _arg<String>(args, 'execution_id');
    if (id != null) {
      final e = executions.get(id);
      if (e == null) throw ToolError('Unknown execution "$id".');
      // An explicit project must own the execution: a client addressing one
      // project can never read, review or cancel another project's work.
      final named = args['project'];
      if (named != null && named != e.projectId) {
        throw ToolError(
          'Execution "$id" belongs to project "${e.projectId}", not '
          '"$named". Nothing was changed.',
        );
      }
      return e;
    }
    final p = _project(args);
    final e = activeOnly
        ? executions.activeFor(p.id)
        : (executions.activeFor(p.id) ??
              executions.recent(p.id, limit: 1).firstOrNull);
    if (e == null) {
      throw ToolError(
        activeOnly
            ? 'Project "${p.id}" has no active execution.'
            : 'Project "${p.id}" has no executions yet.',
      );
    }
    return e;
  }

  Future<ToolOutput> _result(Map<String, Object?> args) async {
    var e = _findExecution(args);
    final wait = (_arg<int>(args, 'wait_seconds') ?? 0).clamp(0, 100);
    await executions.waitFor(e.id, Duration(seconds: wait));
    e = executions.get(e.id)!;
    final p = config.project(e.projectId);
    if (isActive(e.state) || p == null) return _progress(e, p);
    review?.service.completions?.noteReviewRequest(e, 'get_task_result');
    return _finished(
      e,
      p,
      includeStatus: _arg<bool>(args, 'include_status') ?? true,
      includeDiff: _arg<bool>(args, 'include_diff') ?? true,
      diffOffset: _arg<int>(args, 'diff_offset') ?? 0,
    );
  }

  ToolOutput _progress(Execution e, ProjectConfig? p) {
    final s = executions.liveSummary(e.id);
    final elapsed = e.duration;
    // A held execution is reported as HELD with who acts next, never as queued or running (2026-11-24).
    final run = runStatusOf(e, p);
    final held = run['state'] == 'held';
    final buf = StringBuffer()
      ..writeln('# Execution ${e.id} — ${held ? 'HELD (not started)' : e.state.name.toUpperCase()}')
      ..writeln('Project: ${p?.name ?? e.projectId}')
      ..writeln(
        '- Phase: ${executions.phase(e.id) ?? (e.state == ExecutionState.queued ? (e.heldReason == null ? 'snapshotting working tree / launching' : 'held before launch: ${e.heldReason}') : 'claude')}',
      )
      ..writeln(
        '- Elapsed: ${_fmt(elapsed)} of ${e.deadlineMinutes} min limit',
      );
    if (s != null) {
      buf
        ..writeln(
          '- Stream events: ${s.eventCount}; tool calls: ${s.toolCalls}; '
          'shell commands: ${s.commands.length} '
          '(${s.testCommands.length} test-like)',
        )
        ..writeln('- Files edited so far: ${s.filesEdited.length}');
      if (s.recentActivity.isNotEmpty) {
        buf.writeln('\n## Recent activity');
        for (final a in s.recentActivity) {
          buf.writeln('- $a');
        }
      }
    }
    buf.writeln(
      held
          ? '\nNot running: held. Next: ${run['next_actor']} — ${run['next_action']}'
                '${run['action_command'] == null ? '' : '\nCommand: ${run['action_command']}'}'
          : '\nStill running. Call get_task_result again later '
                '(wait_seconds up to 100), or stop_claude_task to cancel.',
    );
    return ToolOutput(buf.toString(), {
      'execution_id': e.id,
      'project': e.projectId,
      'run_status': run,
      if (held) 'held_reason': run['held_reason'],
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel:
          e.reportedModel ?? s?.reportedModel ?? AgentIds.unverifiedModel,
      if (e.effort != null) BridgeKeys.effort: e.effort,
      'state': e.state.name,
      'elapsed_seconds': elapsed?.inSeconds,
      'tool_calls': s?.toolCalls,
    });
  }

  static String _branchLine(Map<String, Object?>? b) => switch (b?['state']) {
    'finished_on_wrong_branch' =>
      '**Finished on wrong branch**: ${b!['found_branch']} (commit ${b['run_commit'] ?? b['found_head']}). '
          '${b['reason']} Next: owner — ${b['action']}\n',
    'returned_to_allowed_branch' => 'Branch: ${b!['note']}\n',
    _ => '',
  };

  ToolOutput _finished(
    Execution e,
    ProjectConfig p, {
    required bool includeStatus,
    required bool includeDiff,
    required int diffOffset,
  }) {
    final ev = executions.readEvidence(e) ?? const {};
    final git = (ev['git'] as Map?) ?? const {};
    final claude = (ev['claude'] as Map?) ?? const {};
    final status = (ev['status_file'] as Map?) ?? const {};
    final reportedModel =
        e.reportedModel ??
        (ev[BridgeKeys.reportedModel] as String?) ??
        (claude[BridgeKeys.reportedModel] as String?) ??
        AgentIds.unverifiedModel;
    final buf = StringBuffer()
      ..writeln('# Execution ${e.id} — ${e.state.name.toUpperCase()}')
      // Written only when the branch rule acted (2026-11-24); every other result reads exactly as before.
      ..write(_branchLine(e.branchCheck))
      ..writeln(
        'Project: ${p.name} (${p.id}) · agent ${e.agent} '
        '(requested model: ${e.requestedModel ?? '-'}, '
        'reported model: $reportedModel'
        '${e.effort != null ? ', effort: ${e.effort}' : ''}) · '
        'started ${e.startedAt?.toIso8601String() ?? '-'} · '
        'duration ${_fmt(e.duration)} · session '
        '${e.resumedSessionId != null ? 'continued' : 'new'}'
        '${e.resumeFallback ? ' (previous session could not be resumed; started fresh)' : ''}',
      );
    if (e.error != null) buf.writeln('\n**Error:** ${e.error}');
    if (e.interrupted) {
      buf.writeln('**Interrupted:** the bridge stopped while this task ran.');
    }

    final agentName = agentDisplayName(e.agent);
    buf
      ..writeln('\n## Verified by the bridge')
      ..writeln(
        '- $agentName exit code: ${claude['exit_code'] ?? e.exitCode ?? 'none'}; '
        'result: ${claude['result_subtype'] ?? 'no result event'}'
        '${claude['is_error'] == true ? ' (is_error)' : ''}; turns: '
        '${claude['num_turns'] ?? '-'}; cost: '
        '${claude['total_cost_usd'] != null ? '\$${(claude['total_cost_usd'] as num).toStringAsFixed(3)} ($agentName usage estimate, not an actual charge)' : '-'}',
      );
    if (git['available'] == true) {
      final files = (git['changed_files'] as List?) ?? const [];
      buf.writeln(
        '- Files changed by this task (working-tree snapshot diff): '
        '${files.length}',
      );
      for (final f in files.take(80)) {
        buf.writeln('  - $f');
      }
      if (files.length > 80) {
        buf.writeln('  - … ${files.length - 80} more (see diffstat)');
      }
      if (git['new_commits'] != null) {
        buf.writeln(
          '- Commits created: ${(git['new_commits'] as List).join('; ')}',
        );
      }
      if ((git['diffstat'] as String? ?? '').isNotEmpty) {
        buf.writeln('```\n${git['diffstat']}\n```');
      }
    } else {
      buf.writeln(
        '- Git evidence unavailable: ${git['error'] ?? git['note'] ?? 'unknown'}',
      );
    }
    buf.writeln(
      '- ${p.statusFile}: ${status['changed'] == true ? 'UPDATED by this task' : 'NOT changed by this task'}',
    );
    final verify = (ev['bridge_verify_commands'] as List?) ?? const [];
    if (verify.isNotEmpty) {
      buf.writeln('- Verification commands run by the bridge:');
      for (final v in verify.cast<Map>()) {
        buf
          ..writeln(
            '  - `${v['command']}` → ${v['passed'] == true ? 'PASSED' : 'FAILED'}'
            ' (exit ${v['exit_code'] ?? '-'}, ${v['duration_seconds'] ?? '-'}s)'
            '${v['error'] != null ? ' ${v['error']}' : ''}',
          )
          ..writeln(_fence(v['output_tail'] as String? ?? '', indent: '    '));
      }
    }
    final tests = (claude['test_commands'] as List?) ?? const [];
    buf.writeln(
      '- Test/analysis commands observed in the $agentName transcript: '
      '${tests.length} (of ${claude['commands_run'] ?? 0} shell commands; '
      'status as recorded by the $agentName harness)',
    );
    for (final t in tests.cast<Map>()) {
      buf
        ..writeln('  - `${t['command']}` → ${t['result']}')
        ..writeln(_fence(t['output_tail'] as String? ?? '', indent: '    '));
    }
    final denials = (claude['permission_denials'] as List?) ?? const [];
    buf.writeln('- Permission denials: ${denials.isEmpty ? 'none' : ''}');
    for (final d in denials) {
      buf.writeln('  - ${jsonEncode(d)}');
    }
    if (ev['stderr_tail'] != null) {
      buf.writeln(
        '- $agentName stderr (tail):\n${_fence(ev['stderr_tail'] as String)}',
      );
    }

    buf
      ..writeln(
        '\n## $agentName final response (its own claims — not verified by the bridge)',
      )
      ..writeln(claude['final_response'] ?? '(no final response)');

    if (includeStatus) {
      final snap = StatusSnapshot.read(p);
      final d = describeStatus(snap);
      buf.writeln(
        '\n## Current ${p.statusFile}'
        '${d['complete'] == false ? ' (${d['truncation_notice']})' : ''}\n',
      );
      buf.writeln(d['text'] ?? d['note']);
    }

    final raw = executions.readDiff(e);
    final diff = raw == null ? null : redact(raw);
    var diffComplete = true;
    if (includeDiff && diff != null && diff.isNotEmpty) {
      final start = diffOffset.clamp(0, diff.length);
      final end = (start + diffPageChars).clamp(0, diff.length);
      diffComplete = start == 0 && end == diff.length;
      buf.writeln(
        '\n## Diff of this task'
        '${diffComplete ? '' : ' — characters $start-$end of ${diff.length}; '
                  'call get_task_result with diff_offset=$end for more'}',
      );
      buf.writeln('```diff\n${diff.substring(start, end)}\n```');
    }

    buf
      ..writeln('\n## Local evidence files')
      ..writeln('- Raw $agentName stream: ${e.stdoutPath}')
      ..writeln('- Full diff: ${e.diffPath}')
      ..writeln('- Evidence JSON: ${e.evidencePath}');

    return ToolOutput(buf.toString(), {
      'execution_id': e.id,
      'project': p.id,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: reportedModel,
      if (e.effort != null) BridgeKeys.effort: e.effort,
      'state': e.state.name,
      'error': e.error,
      'exit_code': claude['exit_code'] ?? e.exitCode,
      'result_subtype': claude['result_subtype'],
      'changed_files': git['changed_files'],
      'status_file_changed': status['changed'],
      'test_commands_observed': tests.length,
      'bridge_verify_passed': verify.isEmpty
          ? null
          : verify.every((v) => (v as Map)['passed'] == true),
      'permission_denials': denials.length,
      'diff_complete': diffComplete,
      'session_id': claude['session_id'],
    });
  }

  Future<ToolOutput> _stop(Map<String, Object?> args) async {
    final e = _findExecution(args, activeOnly: true);
    if (!isActive(e.state)) {
      return ToolOutput('Execution ${e.id} is already ${e.state.name}.', {
        'execution_id': e.id,
        'state': e.state.name,
      });
    }
    final automation = control?.control;
    final stopped = automation != null
        ? await automation.cancelExecution(
            e.id,
            by: 'ChatGPT (stop_claude_task)',
            reason: _arg<String>(args, 'reason'),
          )
        : await executions.stop(e.id);
    return ToolOutput(
      'Execution ${stopped.id} is now ${stopped.state.name}. Automation '
      'settings were not changed, and this cancelled work will not restart '
      'automatically. Its process tree '
      'was terminated; logs and partial evidence are kept. Use '
      'get_task_result for details.'
      '${stopped.error != null ? '\nNote: ${stopped.error}' : ''}',
      {'execution_id': stopped.id, 'state': stopped.state.name},
    );
  }
}

String _fmt(Duration? d) {
  if (d == null) return '-';
  final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
  return h > 0 ? '${h}h ${m}m ${s}s' : '${m}m ${s}s';
}

String _fence(String text, {String indent = ''}) {
  if (text.trim().isEmpty) return '$indent(no output)';
  final safe = text.replaceAll('```', "'''");
  return '$indent```\n${safe.split('\n').map((l) => '$indent$l').join('\n')}\n$indent```';
}

/// What an assignment declares about itself (run_claude_task and
/// propose_next_assignment): checked by the operation-scoped launch rules.
final assignmentScopeProperties = <String, Object?>{
  'protected_operations': {
    'type': 'array',
    'items': {'type': 'string', 'enum': protectedCategories.keys.toList()},
    'description':
        'The protected operations this assignment performs (empty or absent: '
        'routine engineering only): '
        '${protectedCategories.entries.map((e) => '${e.key} = ${e.value}').join('; ')}. '
        'Each needs an owner authorization in force (authorize_assignment); '
        'one granted for this exact assignment applies by itself.',
  },
  'owner_authorization_id': {
    'type': 'string',
    'description':
        'The owner authorization covering protected_operations, for a '
        'correction of work launched under it (continuation_kind '
        '"correction", following that work): it needs no second approval. '
        'Only with protected_operations: a routine correction names no '
        'authorization. Omitting it keeps the link an earlier publication of '
        'the same text recorded; release_owner_authorization_id removes it. '
        'Any other protected work, another target or a next step, needs a '
        'new approval.',
  },
  'protected_target': {
    'type': 'string',
    'maxLength': 200,
    'description':
        'What the protected work acts on (for example "production '
        'database"). The owner\'s authorization is bound to it; a '
        'different target needs a new approval.',
  },
  'depends_on_decisions': {
    'type': 'array',
    'items': {'type': 'string'},
    'description':
        'Unresolved owner decisions whose outcome this assignment needs: it '
        'waits for them.',
  },
  'independent_of_decisions': {
    'type': 'array',
    'items': {'type': 'string'},
    'description':
        'Unresolved owner decisions this assignment does not touch: it '
        'proceeds, their operations are excluded from the run, and the '
        'decisions stay pending for the owner.',
  },
};
