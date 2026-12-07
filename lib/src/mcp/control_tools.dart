import 'dart:convert';
import 'dart:io';

import '../config.dart';
import '../errors.dart';
import '../execution/branch_rule.dart';
import '../execution/execution.dart';
import '../review/automation.dart';
import '../review/bridge_constants.dart';
import '../review/continuation.dart' show launchBlockerOf;
import '../review/decisions.dart' show routineOperations;
import '../review/owner_authorizations.dart';
import '../review/owner_decisions.dart';
import '../security/redact.dart';
import 'tools.dart';

/// The user's controls and prompt visibility over MCP: status, the full
/// current prompt, the next planned assignment, and pause / stop / resume.
class ControlTools {
  ControlTools(
    this.control, {
    this.resumeRequiresLocal = false,
    this.approvalCenterUrl,
  });

  final AutomationControl control;

  /// Where the owner opens the Bridge Monitor's Approval Center.
  final String? approvalCenterUrl;

  /// The Owner Approval Center over this bridge's decision store (the same
  /// records the dashboard reads and changes).
  OwnerDecisionCenter? get center {
    final d = control.autonomy?.decisions;
    if (d == null) return null;
    return _center ??= OwnerDecisionCenter(
      d,
      approvalCenterUrl: approvalCenterUrl,
      authorizationsLocalOnly: resumeRequiresLocal,
    );
  }

  /// The live server shares one center with the dashboard.
  set center(OwnerDecisionCenter? c) => _center = c;

  OwnerDecisionCenter? _center;

  /// When set, resume is only possible on the Mac (dashboard or CLI).
  final bool resumeRequiresLocal;

  static const names = {
    'get_automation_status',
    'get_current_prompt',
    'propose_next_assignment',
    'submit_assignment_decision',
    'authorize_assignment',
    'revoke_owner_authorization',
    'pause_automation',
    'stop_automation',
    'resume_automation',
    'resolve_user_decision',
    'list_owner_decisions',
    'get_owner_decision',
    'submit_owner_decision',
    'apply_standing_authorization',
    'authorize_cancelled_execution_recovery',
    'list_queued_requests',
    'enqueue_request',
    'cancel_queued_request',
    'move_queued_request',
  };

  List<Map<String, Object?>> definitions(
    Map<String, Object?> projectProp,
    List<Object?> security,
  ) {
    Map<String, Object?> tool(
      String name,
      String title,
      String description,
      Map<String, Object?> props, {
      List<String> required = const [],
      bool readOnly = false,
      bool destructive = false,
    }) => {
      'name': name,
      'title': title,
      'description': description,
      'inputSchema': {
        'type': 'object',
        'properties': {'project': projectProp, ...props},
        if (required.isNotEmpty) 'required': required,
        'additionalProperties': false,
      },
      'annotations': {
        'title': title,
        'readOnlyHint': readOnly,
        'destructiveHint': destructive,
        'idempotentHint': true,
        'openWorldHint': false,
      },
      'securitySchemes': security,
    };
    return [
      tool(
        'list_queued_requests',
        'List the owner\'s waiting requests',
        'The project\'s request queue: counts, the task in progress, every '
            'waiting request in order with its queue_id, version, title, the '
            'first 300 characters and the sha256 of its text, why the next one '
            'waits (or that it starts automatically), planned requests and the '
            'last few closed ones. full=true returns every request with its '
            'complete text and history, as the Monitor shows them. Read-only.',
        {
          'full': {'type': 'boolean', 'description': 'Return every request with its complete text and history (large). Default false.'},
        },
        readOnly: true,
      ),
      tool(
        'enqueue_request',
        'Add a request to the waiting list',
        'Call ONLY after the owner asked in this conversation to queue this '
            'request, quoting user_request. Adds it to the same waiting list '
            'the Monitor uses. Queuing never starts, approves or authorizes '
            'anything; the request waits for the reviewer under the normal '
            'review and approval rules. Retrying with the same request_id and '
            'text records it once; the same request_id with different text '
            'is refused.',
        {
          'title': {'type': 'string', 'description': '3 to 120 characters.'},
          'text': {'type': 'string', 'description': 'The full request text.'},
          'request_id': {
            'type': 'string',
            'description': 'Your stable id for this request (8+ characters), reused on every retry.',
          },
          'user_request': {
            'type': 'string',
            'description': 'The owner\'s own words asking for this request to be queued.',
          },
        },
        required: ['title', 'text', 'request_id', 'user_request'],
      ),
      tool(
        'cancel_queued_request',
        'Cancel one waiting request',
        'Call ONLY after the owner asked in this conversation to cancel this '
            'exact waiting request, quoting user_request. Cancels only that '
            'request in the same waiting list the Monitor uses (the owner can '
            'undo it there for 10 minutes); the running task and other '
            'requests are untouched. Refused for a request that already has '
            'a proposal or has started.',
        {
          'queue_id': {'type': 'string'},
          'expected_version': {'type': 'string', 'description': 'The version from list_queued_requests.'},
          'request_id': {
            'type': 'string',
            'description': 'Your stable id for this cancellation (8+ characters), reused on every retry.',
          },
          'user_request': {'type': 'string'},
        },
        required: ['queue_id', 'expected_version', 'request_id', 'user_request'],
      ),
      tool(
        'move_queued_request',
        'Move one waiting request in the queue',
        'Call ONLY after the owner asked in this conversation to reorder the '
            'queue, quoting user_request. Moves exactly one WAITING request up, '
            'down, or to a place in the waiting list (to_position 1 is next). '
            'Only the order changes: no text, approval or other request is '
            'touched, and nothing starts. Refused for a request that has a '
            'proposal or has started, or when expected_version is stale.',
        {
          'queue_id': {'type': 'string'},
          'expected_version': {'type': 'string', 'description': 'The version from list_queued_requests.'},
          'direction': {'type': 'string', 'enum': ['up', 'down']},
          'to_position': {'type': 'integer', 'minimum': 1, 'description': 'The place in the waiting list (1 is next). Give this or direction.'},
          'request_id': {
            'type': 'string',
            'description': 'Your stable id for this move (8+ characters), reused on every retry.',
          },
          'user_request': {'type': 'string'},
        },
        required: ['queue_id', 'expected_version', 'request_id', 'user_request'],
      ),
      tool(
        'get_automation_status',
        'Automation status and next planned assignment',
        'Whether engineering automation for the project is enabled, paused '
            'or stopped (and by whom), the running execution, the approved '
            'batch, and the next planned assignment with its complete '
            'prompt, objective and acceptance criteria. Use for "show me the '
            'next planned assignment". The request queue is summarized '
            '(as list_queued_requests); full=true adds every request\'s '
            'complete text and history. Read-only.',
        {
          'full': {'type': 'boolean', 'description': 'Include the full request queue (every request\'s complete text and history). Default false.'},
        },
        readOnly: true,
      ),
      tool(
        'get_current_prompt',
        'Show the Claude Code prompt',
        'The complete, untruncated assignment sent to Claude Code for an '
            'execution (default: the running one, else the latest), with its '
            'objective, acceptance criteria and batch cycle. Use for "show me '
            'the current Claude prompt". Read-only.',
        {
          'execution_id': {'type': 'string'},
        },
        readOnly: true,
      ),
      tool(
        'propose_next_assignment',
        'Publish the next planned assignment',
        'Record the next assignment before launching it, so the user can '
            'read the complete prompt on the dashboard and pause or stop '
            'first. Show the same complete prompt, objective and acceptance '
            'criteria in your reply. Publishing a complete autonomous proposal '
            'durably schedules it through the existing reconciler when the explicit '
            'project authorization and all safety gates permit. An owner-approved '
            'proposal waits for submit_assignment_decision.',
        {
          'assignment': {'type': 'string', 'minLength': 20},
          'objective': {'type': 'string', 'minLength': 5},
          'milestone_number': {
            'type': 'integer',
            'minimum': 1,
            'description': 'Optional engineering milestone number (Cycle N).',
          },
          'milestone_name': {'type': 'string', 'maxLength': 200},
          'acceptance_criteria': {'type': 'string', 'minLength': 5},
          'starts_automatically': {
            'type': 'boolean',
            'description':
                'True schedules this exact proposal under existing explicit project '
                'autonomy or batch authority; false requires exact owner approval '
                'even when autonomy is enabled. Omission uses the current explicit '
                'autonomy/batch mode. Automation Enabled alone grants no authority.',
          },
          'queue_id': {'type': 'string', 'description': 'The waiting owner request to carry out (see next_for_reviewer in get_automation_status). Its saved text is used exactly; the owner is not asked to retype it. The proposal then follows every normal review, approval and authorization rule.'},
          'follows_execution_id': {'type': 'string', 'description': 'Exact reviewed predecessor. Required for continuation; omission uses the latest reviewed execution for older clients.'},
          'continuation_kind': {'type': 'string', 'enum': ['next', 'correction']},
          'correction_reason': {'type': 'string'},
          'tests_to_rerun': {'type': 'string'},
          'hypothesis_id': {'type':'string','description':'Stable hypothesis identity. Autonomous work following a rejected experiment must choose a different identity and a different evidence-backed assignment.'},
          BridgeKeys.agent: {
            'type': 'string',
            'enum': AgentIds.supported,
            'description':
                'Optional execution agent override ("claude" or "agy") to freeze into this proposal. Defaults to the project\'s configured default agent.',
          },
          BridgeKeys.model: {
            'type': 'string',
            'description':
                'Optional model ID override to freeze into this proposal (inspect get_agent_capabilities).',
          },
          BridgeKeys.effort: {
            'type': 'string',
            'enum': allowedClaudeEfforts.toList(),
            'description':
                'Optional effort override to freeze into this proposal (claude only).',
          },
          'protected_operations_excluded': {'type': 'boolean', 'description': 'True only when the proposal excludes all predecessor denied operations; they remain excluded in the launched prompt.'},
          'release_owner_authorization_id': {'type': 'string', 'description': 'Removes the owner authorization link this exact assignment text keeps from an earlier publication (omitting or nulling owner_authorization_id keeps it). Name the exact linked id, with no owner_authorization_id. Accepted only when the proposal declares no protected operation or experiment step: routine work then runs under standing routine authority. Protected work keeps its exact authorization; the release is refused. Earlier proposals, approvals and grants are kept unchanged.'},
          ...assignmentScopeProperties,
        },
        required: ['assignment', 'objective', 'acceptance_criteria'],
      ),
      tool(
        'submit_assignment_decision',
        'Approve or reject the exact proposed assignment',
        'Call ONLY after the owner explicitly approves or rejects this exact '
            'proposal in this conversation, quoting user_request; NEVER '
            'from an event-triggered or scheduled run. Approval is durable '
            'and launches through run_claude_task when every gate permits. '
            'It never authorizes protected operations or cancelled recovery.',
        {
          'proposal_id': {'type': 'string'},
          'outcome': {'type': 'string', 'enum': ['approve', 'reject']},
          'user_request': {'type': 'string', 'minLength': 10},
        },
        required: ['proposal_id', 'outcome', 'user_request'],
      ),
      tool(
        'authorize_assignment',
        'Record the owner\'s authorization of protected work',
        'Record the owner\'s explicit approval of protected operations '
            '(${protectedCategories.entries.map((e) => '${e.key} = ${e.value}').join('; ')}) '
            'within a stated scope, quoting their own words from this '
            'conversation in user_request. Call ONLY when the owner '
            'explicitly approves that work here; never from an '
            'event-triggered or scheduled run. It is bound to this '
            'authenticated connection, and by default to the planned '
            'assignment (propose_next_assignment). An autonomous plan then '
            'launches with no further approval; an owner-approved plan '
            '(starts_automatically false) still waits for the owner to '
            'approve that exact proposal (submit_assignment_decision or the '
            'Monitor). The result says which (launch_after_authorization). '
            'A correction of that work that performs '
            'those protected operations names it (owner_authorization_id) and '
            'needs none either; a routine correction names none. It never covers '
            'another protected operation, resolves no pending decision and '
            'starts nothing. Routine engineering needs no authorization.',
        {
          'operations': {
            'type': 'array',
            'items': {
              'type': 'string',
              'enum': protectedCategories.keys.toList(),
            },
          },
          'scope': {
            'type': 'string',
            'minLength': 10,
            'maxLength': 2000,
            'description':
                'Exactly what the owner approved, and what stays excluded.',
          },
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The owner's own words approving it.",
          },
          'decision_id': {
            'type': 'string',
            'description':
                'A pending protected-operation decision the owner approved: '
                'the authorization is bound to exactly its stated operation, '
                'target and limits (operations and scope are then optional).',
          },
        },
        required: ['user_request'],
      ),
      tool(
        'revoke_owner_authorization',
        'Revoke an owner authorization',
        'Record that the owner withdrew or denied an authorization, quoting '
            'their words: every later launch naming it is refused. The '
            'record and its history are kept. A running task is not '
            'stopped (stop_automation does that).',
        {
          'authorization_id': {'type': 'string'},
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The owner's own words withdrawing it.",
          },
        },
        required: ['authorization_id', 'user_request'],
        destructive: true,
      ),
      tool(
        'pause_automation',
        'Pause automation',
        'Pause engineering automation for the project: no new Claude Code '
            'task starts (by anyone, scheduled or not) until the user '
            'explicitly resumes. A running task is allowed to finish; '
            'state, logs and pending reviews are kept.',
        {
          'reason': {'type': 'string', 'maxLength': 500},
        },
      ),
      tool(
        'stop_automation',
        'Stop automation (the running task keeps running)',
        'Stop engineering automation for the project: no new autonomous '
            'task starts until the user explicitly resumes. The currently '
            'running Claude Code task is NOT cancelled and finishes '
            'normally; its completion event, evidence and independent '
            'review continue, and a ready successor is retained, not '
            'launched. To cancel a task use stop_claude_task on its exact '
            'execution id. Safe to repeat.',
        {
          'reason': {'type': 'string', 'maxLength': 500},
        },
      ),
      tool(
        'resume_automation',
        'Resume automation',
        'Re-enable engineering work after a pause or stop. Call ONLY when '
            'the user explicitly asks in this conversation, and quote their '
            'words in user_request; never from a scheduled task. Resume '
            'starts nothing: it reports pending executions, reviews and '
            'unresolved errors, and a cancelled assignment is never '
            'restarted automatically.',
        {
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The user's own words asking to resume.",
          },
        },
        required: ['user_request'],
        destructive: true,
      ),
      tool(
        'resolve_user_decision',
        'Record the user\'s decision',
        'Record the owner\'s decision on a decision a review required, with '
            'their own words from this conversation in user_request. Call '
            'ONLY when the owner explicitly decided or approved it here; never '
            'from a scheduled or event-triggered run. A judgment decision '
            '(architecture, domain interpretation) is resolved with their '
            'decision. A protected-operation decision (a deployment, for '
            'example) is authorized by their explicit approval: bound to this '
            'authenticated connection and to exactly the decision\'s stated '
            'operation, target and limits (the same record as '
            'authorize_assignment with decision_id). A general instruction to '
            'continue is neither. The review stays unchanged.',
        {
          'decision_id': {'type': 'string'},
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The user's own words deciding the question.",
          },
          'decision': {'type': 'string', 'maxLength': 1000},
        },
        required: ['decision_id', 'user_request'],
      ),
      tool(
        'apply_standing_authorization',
        'Apply the owner\'s routine-operation authorization',
        'For a pending protected-operation decision that only asks for a '
            'routine development operation the owner authorized permanently '
            '(category: ${routineOperations.entries.map((e) => '${e.key} = ${e.value.label}').join('; ')}), '
            'record that the standing authorization covers it, so '
            'development continues without a fresh approval. The bridge '
            'refuses it when the operation does not positively match the '
            'category or mentions anything consequential (production, '
            'publishing, deployment, migrations, credentials, source '
            'authority, irreversible Git, deletion, killing processes, '
            'architecture or domain interpretation). '
            'Judgment decisions are never covered. The review and the '
            'decision history stay as recorded.',
        {
          'decision_id': {'type': 'string'},
          'category': {
            'type': 'string',
            'enum': routineOperations.keys.toList(),
          },
          'reason': {
            'type': 'string',
            'minLength': 10,
            'maxLength': 1000,
            'description': 'Why the operation is only this routine work.',
          },
        },
        required: ['decision_id', 'category', 'reason'],
      ),
      tool(
        'authorize_cancelled_execution_recovery',
        'Authorize recovery after a cancellation',
        'Record the owner\'s explicit authorization to continue development '
            'after an execution they cancelled (stop_claude_task or '
            'stop_automation), quoting their own words from this '
            'conversation in user_request. Call ONLY when the owner '
            'explicitly asks to recover or continue that cancelled work; '
            'never from an event-triggered or scheduled run, and never from '
            'a general instruction to resume. It authorizes exactly one '
            'successor of that execution and starts nothing: launch it with '
            'run_claude_task (follows_execution_id) after get_pending_handoff '
            'says so. The cancellation and its review stay recorded '
            'unchanged. It lifts only the cancellation: the independent '
            'review, user decisions, protected operations, pause and stop '
            'still apply. Repeating it changes nothing.',
        {
          'execution_id': {
            'type': 'string',
            'description': 'The cancelled execution (the latest finished).',
          },
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The owner's own words authorizing recovery.",
          },
        },
        required: ['execution_id', 'user_request'],
      ),
      tool(
        'list_owner_decisions',
        'Owner decisions awaiting the owner',
        'Read-only. Every owner decision of the project (or of all '
            'projects without project): Needs My Decision, Source Reviews '
            'and Resolved / History, each with a short title, why it is '
            'needed, the execution that raised it, its options and '
            'recommended option, consequences, the work that depends on it, '
            'whether unrelated work continues, the actions offered (with '
            'their exact confirmation text) and its version. The same '
            'records as the Bridge Monitor\'s Approval Center. Explain them '
            'to the owner in plain language; never act on them yourself.',
        {},
        readOnly: true,
      ),
      tool(
        'get_owner_decision',
        'One owner decision in full',
        'Read-only. One decision with its complete rationale, evidence, '
            'history and the actions offered, and its current version.',
        {
          'decision_id': {'type': 'string'},
        },
        required: ['decision_id'],
        readOnly: true,
      ),
      tool(
        'submit_owner_decision',
        'Record the owner\'s choice on a decision',
        'Records the owner\'s own choice, from this conversation, on one '
            'decision: approve, choose (an option id), reject or defer, as '
            'offered by get_owner_decision. Call ONLY after the owner '
            'explicitly selected that exact action here, quoting their words '
            'in user_request; never from a model recommendation, a scheduled '
            'task or an event-triggered run. expected_version is the version '
            'you showed them: if the decision changed or was handled '
            'elsewhere (for example in the Bridge Monitor) nothing is '
            'recorded and its current state is returned. A protected '
            'operation\'s approval authorizes exactly its stated operation, '
            'bound to this authenticated connection, and is not marked done '
            'until the Bridge verifies the work. A repeated request_id returns '
            'the recorded result.',
        {
          'decision_id': {'type': 'string'},
          'outcome': {
            'type': 'string',
            'enum': ['approve', 'choose', 'reject', 'defer'],
          },
          'option': {
            'type': 'string',
            'description': 'The option id, for outcome "choose".',
          },
          'expected_version': {'type': 'string'},
          'user_request': {
            'type': 'string',
            'minLength': 10,
            'description': "The owner's own words selecting this action.",
          },
          'comment': {'type': 'string', 'maxLength': 1000},
          'request_id': {
            'type': 'string',
            'maxLength': 100,
            'description': 'Makes a retried submission idempotent.',
          },
        },
        required: [
          'decision_id',
          'outcome',
          'expected_version',
          'user_request',
        ],
      ),
    ];
  }

  Future<ToolOutput> call(
    String name,
    Map<String, Object?> args, {
    required ProjectConfig Function(Map<String, Object?> args) project,
    required Execution Function(Map<String, Object?> args) execution,
    required T? Function<T>(Map<String, Object?> args, String key) arg,
    Map<String, Object?> caller = const {},
  }) async {
    if (name == 'get_current_prompt') {
      final e = execution(args);
      final d = currentPrompt(e);
      return _out('${agentDisplayName(e.agent)} prompt — ${e.id} (${e.lifecycle})', d, {
        'execution_id': e.id,
        'project': e.projectId,
      });
    }
    if (name == 'list_owner_decisions') {
      final c = _requireCenter();
      final only = arg<String>(args, 'project');
      final o = c.overview(project: only == null ? null : project(args).id);
      return _out(
        'Owner decisions — ${o['pending_count']} awaiting the owner',
        o,
        {'pending_count': o['pending_count']},
      );
    }
    final p = project(args);
    switch (name) {
      case 'submit_assignment_decision':
        if (resumeRequiresLocal) {
          throw ToolError('Assignment decisions must be recorded locally under this project policy.');
        }
        final id = arg<String>(args, 'proposal_id');
        final outcome = arg<String>(args, 'outcome');
        final request = arg<String>(args, 'user_request');
        if (id == null || outcome == null || request == null) {
          throw ToolError('proposal_id, outcome and user_request are required.');
        }
        try {
          final plan = control.decideProposal(p.id, id,
            outcome: outcome, userRequest: request, caller: caller);
          return _out('Assignment decision recorded.', plan, {
            'project': p.id, 'proposal_id': id,
            'approval': (plan['approval'] as Map)['state'],
          });
        } on StateError catch (e) {
          throw ToolError(e.message);
        }
      case 'get_owner_decision':
        final id = arg<String>(args, 'decision_id') ?? '';
        final d = _requireCenter().get(p.id, id);
        if (d == null) throw ToolError('Unknown decision "$id" for ${p.id}.');
        return _out('Owner decision — ${d['title']} (${d['state_label']})', d, {
          'project': p.id,
          'decision_id': id,
          'state': d['state'],
          'version': d['version'],
        });
      case 'submit_owner_decision':
        final id = arg<String>(args, 'decision_id');
        final req = arg<String>(args, 'user_request');
        final outcome = arg<String>(args, 'outcome');
        final version = arg<String>(args, 'expected_version');
        if (id == null ||
            outcome == null ||
            version == null ||
            req == null ||
            req.trim().length < 10) {
          throw ToolError(
            'decision_id, outcome, expected_version and the owner\'s own '
            'words (user_request) are required. Nothing was recorded.',
          );
        }
        try {
          final r = _requireCenter().submit(
            p.id,
            id,
            outcome: outcome,
            option: arg<String>(args, 'option'),
            expectedVersion: version,
            userRequest: req,
            caller: caller,
            source: 'chatgpt',
            requestId: arg<String>(args, 'request_id'),
            comment: arg<String>(args, 'comment'),
          );
          final d = r['decision'] as Map<String, Object?>;
          return _out(
            r['unchanged'] == true
                ? 'This submission was already recorded: ${d['state_label']}.'
                : 'Recorded: ${d['title']} is now ${d['state_label']}.',
            r,
            {
              'project': p.id,
              'decision_id': id,
              'state': d['state'],
              'unchanged': r['unchanged'],
            },
          );
        } on DecisionConflict catch (e) {
          throw ToolError(
            '${e.message} Current: ${jsonEncode({'state': e.current['state'], 'state_label': e.current['state_label'], 'version': e.current['version'], 'resolution': e.current['resolution']})}',
          );
        } on StateError catch (e) {
          throw ToolError(e.message);
        } on ArgumentError catch (e) {
          throw ToolError('${e.message}');
        }
      case 'apply_standing_authorization':
        final decisions = control.autonomy?.decisions;
        if (decisions == null) {
          throw ToolError('User decisions are not tracked by this bridge.');
        }
        final id = arg<String>(args, 'decision_id');
        final category = arg<String>(args, 'category');
        final reason = arg<String>(args, 'reason');
        if (id == null || category == null || reason == null) {
          throw ToolError('decision_id, category and reason are required.');
        }
        try {
          final d = decisions.applyStandingAuthorization(
            p.id,
            id,
            category: category,
            reason: reason,
            by: 'ChatGPT (apply_standing_authorization)',
          );
          return _out(
            'Decision $id is covered by the owner\'s standing authorization '
            '($category). The review itself is unchanged; call '
            'get_pending_handoff for the continuation.',
            d,
            {'project': p.id, 'decision_id': id, 'state': d['state']},
          );
        } on StateError catch (e) {
          throw ToolError(e.message);
        } on ArgumentError catch (e) {
          throw ToolError('${e.message}');
        }
      case 'authorize_assignment' || 'revoke_owner_authorization':
        final autonomy = control.autonomy;
        if (autonomy == null) {
          throw ToolError('Owner authorizations are not tracked here.');
        }
        if (resumeRequiresLocal) {
          throw ToolError(
            'Owner authorizations are configured to work only on the Mac '
            '(as resume is); none was recorded.',
          );
        }
        final req = arg<String>(args, 'user_request') ?? '';
        try {
          if (name == 'revoke_owner_authorization') {
            final id = arg<String>(args, 'authorization_id') ?? '';
            final a = autonomy.authorizations.revoke(
              p.id,
              id,
              userRequest: req,
              caller: caller,
              by: 'ChatGPT (revoke_owner_authorization, the owner\'s words)',
            );
            return _out(
              'Owner authorization $id is revoked; launches naming it are '
              'refused.',
              a,
              {'project': p.id, 'authorization_id': id, 'state': a['state']},
            );
          }
          final decisionId = arg<String>(args, 'decision_id');
          if (decisionId != null) {
            final decisions = control.autonomy?.decisions;
            if (decisions == null) {
              throw ToolError('User decisions are not tracked by this bridge.');
            }
            final d = decisions.authorizeDecision(
              p.id,
              decisionId,
              userRequest: req,
              caller: caller,
              by: 'ChatGPT (authorize_assignment, the owner\'s words)',
              operations: {
                for (final o in (args['operations'] as List?) ?? const []) '$o',
              },
            );
            return _authorized(p.id, decisionId, d);
          }
          final planned = (control.read(p.id)['planned'] as Map?) ?? const {};
          // Exactly the planned assignment's text and its declared target.
          // A launched plan is still the same plan: approving it again with the
          // same words is identical; with changed words, a new version.
          final forPlan = const {
            'planned',
            'launched',
          }.contains(planned['status']);
          final a = autonomy.authorizations.grant(
            p.id,
            operations: {
              for (final o in (args['operations'] as List?) ?? const []) '$o',
            },
            scope: arg<String>(args, 'scope') ?? '',
            userRequest: req,
            caller: caller,
            by: 'ChatGPT (authorize_assignment, the owner\'s words)',
            planSha: forPlan ? planned['sha256'] as String? : null,
            objective: forPlan ? planned['objective'] as String? : null,
            target: forPlan ? _plannedTarget(planned) : null,
          );
          final c = control.continuation.evaluate(p.id)?.toJson();
          final launch = _launchAfterAuthorization(forPlan ? planned : null, c);
          return _out(
            'Owner authorization ${a['id']} is recorded '
            '(${(a['operations'] as List).join(', ')}). ${launch['summary']}',
            {...a, 'continuation': c, 'launch_after_authorization': launch},
            {
              'project': p.id,
              'authorization_id': a['id'],
              'state': a['state'],
              'unchanged': a['unchanged'],
              'planned_eligible': (c?['planned'] as Map?)?['eligible'],
              'launch_after_authorization': launch['state'],
              'starts_now': launch['starts_now'],
            },
          );
        } on StateError catch (e) {
          throw ToolError(e.message);
        } on ArgumentError catch (e) {
          throw ToolError('${e.message}');
        }
      case 'resolve_user_decision':
        final decisions = control.autonomy?.decisions;
        if (decisions == null) {
          throw ToolError('User decisions are not tracked by this bridge.');
        }
        final id = arg<String>(args, 'decision_id');
        final req = arg<String>(args, 'user_request');
        if (id == null || req == null || req.trim().length < 10) {
          throw ToolError(
            'decision_id and the user\'s own words are required.',
          );
        }
        try {
          final kind = decisions
              .forProject(p.id)
              .where((d) => d['id'] == id)
              .firstOrNull?['kind'];
          if (kind != null && kind != 'judgment') {
            // A protected operation: the owner's explicit approval of it,
            // bound to this authenticated connection and to the decision's
            // exact operation (the same record authorize_assignment makes).
            if (resumeRequiresLocal) {
              throw ToolError(
                'Owner authorizations are configured to work only on the Mac '
                '(as resume is); none was recorded.',
              );
            }
            final d = decisions.authorizeDecision(
              p.id,
              id,
              userRequest: req,
              caller: caller,
              by: 'ChatGPT (resolve_user_decision, the owner\'s words)',
            );
            return _authorized(p.id, id, d);
          }
          final d = decisions.decideByUser(
            p.id,
            id,
            userRequest: req,
            by: 'ChatGPT (resolve_user_decision, the user\'s words)',
            decision: arg<String>(args, 'decision'),
          );
          return _out(
            'Decision $id is ${d['state']}. The review itself is unchanged.',
            d,
            {'project': p.id, 'decision_id': id, 'state': d['state']},
          );
        } on StateError catch (e) {
          throw ToolError(e.message);
        } on ArgumentError catch (e) {
          throw ToolError('${e.message}');
        }
      case 'authorize_cancelled_execution_recovery':
        final autonomy = control.autonomy;
        if (autonomy == null) {
          throw ToolError(
            'Cancellation recovery is not tracked by this bridge.',
          );
        }
        if (resumeRequiresLocal) {
          throw ToolError(
            'Owner authorizations are configured to work only on the Mac '
            '(as resume is); none was recorded.',
          );
        }
        final id = arg<String>(args, 'execution_id');
        final req = arg<String>(args, 'user_request');
        if (id == null || req == null || req.trim().length < 10) {
          throw ToolError(
            'execution_id and the owner\'s own words (user_request) are '
            'required. Nothing was recorded.',
          );
        }
        try {
          final r = autonomy.recoveries.authorize(
            p.id,
            id,
            userRequest: req,
            by: 'ChatGPT (authorize_cancelled_execution_recovery, the owner\'s words)',
          );
          final c = control.continuation.evaluate(p.id)?.toJson();
          return _out(
            r['unchanged'] == true
                ? 'Recovery after $id was already authorized (${r['state']}); nothing changed.'
                : 'Recovery after cancelled $id is authorized. Nothing was started; '
                      'the cancellation and its review are unchanged.',
            {...r, 'continuation': c},
            {
              'project': p.id,
              'execution_id': id,
              'state': r['state'],
              'unchanged': r['unchanged'],
              'continuation_state': c?['state'],
            },
          );
        } on StateError catch (e) {
          throw ToolError('${e.message} Nothing was recorded.');
        } on ArgumentError catch (e) {
          throw ToolError('${e.message} Nothing was recorded.');
        }
      case 'list_queued_requests':
        final d = arg<bool>(args, 'full') == true ? control.requests.view(p.id) : control.requests.compactView(p.id);
        return _out('Requests — ${p.name}: ${(d['waiting'] as List).length} waiting', d, {
          'project': p.id,
          // The count must not shadow the ordered `waiting` rows (queue_id, version, text) the data carries.
          'waiting_count': (d['waiting'] as List).length,
        });
      case 'enqueue_request':
      case 'cancel_queued_request':
      case 'move_queued_request':
        final requestId = arg<String>(args, 'request_id');
        final said = arg<String>(args, 'user_request');
        if (requestId == null || said == null || said.trim().length < 10) {
          throw ToolError(
            'request_id and the owner\'s own words (user_request) are required. Nothing was changed.',
          );
        }
        try {
          final Map<String, Object?> r;
          if (name == 'enqueue_request') {
            final title = arg<String>(args, 'title'), text = arg<String>(args, 'text');
            if (title == null || text == null) throw ToolError('title and text are required. Nothing was changed.');
            r = control.requests.enqueue(p.id, title: title, text: text, requestId: requestId, caller: caller);
          } else if (name == 'move_queued_request') {
            final id = arg<String>(args, 'queue_id'), version = arg<String>(args, 'expected_version');
            if (id == null || version == null) {
              throw ToolError('queue_id and expected_version are required. Nothing was changed.');
            }
            r = control.requests.move(
              p.id,
              id,
              version: version,
              requestId: requestId,
              caller: caller,
              direction: arg<String>(args, 'direction'),
              toPosition: arg<int>(args, 'to_position'),
            );
          } else {
            final id = arg<String>(args, 'queue_id'), version = arg<String>(args, 'expected_version');
            if (id == null || version == null) {
              throw ToolError('queue_id and expected_version are required. Nothing was changed.');
            }
            r = control.requests.cancel(p.id, id, version: version, requestId: requestId, caller: caller);
          }
          return _out(
            '${name == 'enqueue_request' ? 'Queued' : name == 'move_queued_request' ? 'Moved' : 'Cancelled'} “${r['title']}”'
            '${r['unchanged'] == true ? ' (already recorded; nothing changed)' : ''}',
            {'request': r, 'grants_no_authority': true},
            {'project': p.id, 'queue_id': r['queue_id'], 'state': r['state'], 'version': r['version']},
          );
        } on ArgumentError catch (e) {
          throw ToolError('${e.message} Nothing was changed.');
        } on StateError catch (e) {
          throw ToolError('${e.message} Nothing was changed.');
        }
      case 'get_automation_status':
        final d = control.status(p.id);
        if (arg<bool>(args, 'full') != true) d['request_queue'] = control.requests.compactView(p.id);
        if (await control.savedProposal(p.id) case final saved?) d['saved_proposal'] = saved;
        d['launch_blocker'] = launchBlockerOf(d['continuation'] as Map?);
        return _out('Automation — ${p.name}: ${d['state']}', d, {
          'project': p.id,
          'state': d['state'],
        });
      case 'propose_next_assignment':
        final d = await control.proposeFromArguments(p, args);
        // Its real eligibility: the same decision run_claude_task enforces.
        final cont = control.continuation.evaluate(p.id);
        final planned = (cont?.toJson()['planned'] as Map?) ?? const {};
        final gate = cont == null
            ? control.blocker(p.id)
            : planned['launch_blocked_because'] as String?;
        // Eligibility is the continuation's actionable state (a proposal exists, nothing blocks it, authority
        // covers it), never the absence of a gate alone and never standing authority by itself.
        final eligible = cont != null && cont.toJson()['actionable'] == true;
        // The same run state list_queued_requests and get_automation_status report (2026-11-24): an execution this
        // plan started that cannot run is `held` with its reason and next actor, never `launched` or `running`.
        final nowPlanned = (control.read(p.id)['planned'] as Map?) ?? const {};
        final launchedId = nowPlanned['proposal_id'] == d['proposal_id'] ? nowPlanned['execution_id'] as String? : null;
        final launchedRun = launchedId == null ? null : control.manager.get(launchedId);
        final runStatus = launchedRun == null ? null : runStatusOf(launchedRun, p);
        return _out(
          'Planned next assignment recorded for ${p.name}'
          '${gate == null ? '' : ' (it cannot start now: $gate)'}',
          {
            ...d,
            'launch_eligible': eligible,
            'launch_blocked_because': gate,
            'launch_blocker': {...launchBlockerOf(cont?.toJson()), if (cont == null && gate != null) 'reason': gate, if (cont == null && gate != null) 'blocked': true},
            'actionable_state': cont?.toJson()['actionable_state'],
            'authority_permits': cont?.toJson()['authority_permits'],
            'continuation': cont?.toJson(),
            'run_status': ?runStatus,
            if (runStatus?['state'] == 'held') 'held_reason': runStatus!['held_reason'],
          },
          {
            'project': p.id,
            'status': runStatus == null ? 'planned' : '${runStatus['state']}',
            'launch_eligible': eligible,
          },
        );
      case 'pause_automation':
        final d = control.pause(
          p.id,
          by: 'ChatGPT (pause_automation)',
          reason: arg<String>(args, 'reason'),
        );
        return _out(
          'Automation for ${p.name} is ${d['state']}. No new agent task '
          'will start until the user resumes; a running task may finish.',
          d,
          {'project': p.id, 'state': d['state']},
        );
      case 'stop_automation':
        final d = await control.stop(
          p.id,
          by: 'ChatGPT (stop_automation)',
          reason: arg<String>(args, 'reason'),
        );
        return _out(
          'Automation for ${p.name} is STOPPED. '
          '${d['active_execution'] == null ? 'No task is running.' : 'The running task ${d['active_execution']} continues and will finish normally; no successor starts automatically.'}',
          d,
          {'project': p.id, 'state': 'stopped'},
        );
      case 'resume_automation':
        if (resumeRequiresLocal) {
          throw ToolError(
            'Resume is configured to work only on the Mac: use the dashboard '
            'or ./bridge automation resume --project ${p.id}.',
          );
        }
        final req = arg<String>(args, 'user_request');
        if (req == null || req.trim().length < 10) {
          throw ToolError(
            'Quote the user\'s request to resume in user_request.',
          );
        }
        final d = await control.resume(
          p.id,
          by: 'ChatGPT (resume_automation, confirmed by the user)',
          userRequest: req,
        );
        return _out(
          'Automation for ${p.name} is enabled again. Nothing was started.',
          d,
          {'project': p.id, 'state': 'enabled'},
        );
    }
    throw ToolError('Unknown tool "$name".');
  }

  /// The answer to an owner approval of a protected decision.
  static ToolOutput _authorized(
    String projectId,
    String id,
    Map<String, Object?> d,
  ) {
    final a = (d['authorization'] as Map?) ?? const {};
    return _out(
      a['unchanged'] == true
          ? 'Decision $id was already authorized by the owner (${a['id']}); '
                'nothing changed.'
          : 'Decision $id is ${d['state']}: the owner\'s approval is recorded '
                'as ${a['id']}, bound to this connection and to exactly the '
                'decision\'s operation. Nothing was started; the review is '
                'unchanged.',
      d,
      {
        'project': projectId,
        'decision_id': id,
        'state': d['state'],
        'authorization_id': a['id'],
        'unchanged': a['unchanged'],
      },
    );
  }

  /// The complete recorded prompt with its stated purpose.
  static Map<String, Object?> currentPrompt(Execution e) {
    final f = File(e.promptPath);
    final text = f.existsSync() ? redact(f.readAsStringSync()) : null;
    return {
      'execution_id': e.id,
      'project': e.projectId,
      'state': e.lifecycle,
      BridgeKeys.agent: e.agent,
      BridgeKeys.requestedModel: e.requestedModel,
      BridgeKeys.reportedModel: e.reportedModel ?? AgentIds.unverifiedModel,
      if (e.effort != null) BridgeKeys.effort: e.effort,
      'created_at': e.createdAt.toIso8601String(),
      'batch_cycle': e.batchCycle,
      'follows_execution_id': e.followsExecutionId,
      'objective': e.objective,
      'acceptance_criteria': e.acceptanceCriteria,
      'hypothesis_id': e.continuation?['hypothesis_id'],
      'prompt_chars': e.promptChars,
      'prompt': text,
    };
  }

  OwnerDecisionCenter _requireCenter() =>
      center ??
      (throw ToolError('Owner decisions are not tracked by this bridge.'));

  static ToolOutput _out(
    String title,
    Map<String, Object?> data,
    Map<String, Object?> structured,
  ) => ToolOutput.report(title, data, structured);
}

/// The protected target the planned assignment declared, if any.
String? _plannedTarget(Map planned) {
  final scope = planned['scope'];
  return scope is Map ? scope['protected_target'] as String? : null;
}

/// What an owner authorization does to the planned assignment, stated plainly (2026-11-24: a supervisor read "Nothing
/// was started" as "nothing will start", and could not tell whether the owner's approval of the exact proposal was still
/// needed). Derived from the Bridge's own launch evaluation right after the grant, never from the caller's words:
/// - `starts_now`: no gate is left, so the Bridge launches the planned assignment on its next pass (seconds);
/// - `waits_for_owner_approval`: an owner-approved plan (starts_automatically false) still starts only after the owner
///   approves that exact proposal (submit_assignment_decision with its proposal_id, or Approve in the Monitor);
/// - `waits`: another gate holds it (its reason and actor are given);
/// - `already_launched` / `no_planned_assignment`.
Map<String, Object?> _launchAfterAuthorization(Map? planned, Map? continuation) {
  if (planned == null) {
    return {
      'state': 'no_planned_assignment',
      'starts_now': false,
      'summary': 'No planned assignment is bound to it; nothing starts because of it.',
    };
  }
  final id = planned['proposal_id'];
  if (planned['status'] == 'launched') {
    return {
      'state': 'already_launched',
      'starts_now': false,
      'proposal_id': id,
      'execution_id': planned['execution_id'],
      'summary': 'Planned assignment $id had already launched (${planned['execution_id']}); this records the approval '
          'for it and starts nothing new.',
    };
  }
  final view = continuation?['planned'] as Map?;
  final same = view != null && view['proposal_id'] == id;
  if (same && view['needs_user_confirmation'] == true) {
    return {
      'state': 'waits_for_owner_approval',
      'starts_now': false,
      'proposal_id': id,
      'next_actor': 'owner',
      'next_action': 'Approve or reject the exact proposal $id (submit_assignment_decision with that proposal_id and '
          'the owner\'s words, or Approve in the Monitor). It starts only after that approval.',
      'summary': 'It does NOT start yet: proposal $id is owner-approved work and starts only after the owner approves '
          'that exact proposal.',
    };
  }
  if (same && view['eligible'] == true && continuation?['actionable_state'] == 'ready_to_launch') {
    return {
      'state': 'starts_now',
      'starts_now': true,
      'proposal_id': id,
      'next_actor': 'the Bridge',
      'summary': 'Planned assignment $id has no other gate: the Bridge starts it now (within seconds), with no further '
          'approval.',
    };
  }
  final why = (same ? view['launch_blocked_because'] : null) ?? continuation?['blocked_because'];
  return {
    'state': 'waits',
    'starts_now': false,
    'proposal_id': id,
    'blocked_by': continuation?['blocked_by'],
    'blocked_because': why,
    'next_actor': continuation?['blocked_actor'],
    'summary': 'It does not start yet${why == null ? '' : ': $why'}.',
  };
}
