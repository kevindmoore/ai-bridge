import '../review/lineage.dart';
import '../review/evidence_explanations.dart';
import '../review/review_version.dart';
import 'dart:async';
import 'dart:convert';

import '../config.dart';
import '../errors.dart';
import '../execution/execution.dart';
import '../monitor/delivery_status.dart' show deliveryFor;
import '../review/automation.dart';
import '../review/autonomy.dart';
import '../review/completion_events.dart';
import '../review/completion.dart';
import '../review/decisions.dart'
    show routineOperations, unresolvedDecisionStates;
import '../review/continuation_reconciler.dart';
import '../review/owner_decisions.dart';
import '../review/handoff.dart';
import '../review/project_summary.dart';
import '../review/owner_authorizations.dart' show protectedCategories;
import '../review/review_errors.dart';
import '../review/review_claims.dart';
import '../review/review_events.dart';
import '../review/review_service.dart';
import '../review/saved_proposals.dart';
import '../review/successor_verification.dart' show appendSuccessorVerificationOnce, followupLinkOf, removeSuccessorVerification, verificationRuns;
import 'tools.dart';

/// Read-only review tools (plus set_review_status, which writes only the
/// bridge's own review metadata). None of them runs commands, changes the
/// project or reveals files outside a configured project.
class ReviewTools {
  ReviewTools(this.service, {this.automation, this.autonomy});

  /// Persistent routine-development authorization, for the handoff.
  final AutonomyControl? autonomy;

  /// The user's pause / stop control, which the handoff honours first.
  final AutomationControl? automation;

  /// Completion events (GitHub or local), for get_completion_event.
  CompletionEventQueue? events;

  /// Called once a review decision of an execution is recorded (not for an
  /// unchanged repeat): the bridge then wakes the MCP Events task to
  /// continue the cycle, separately from the review.
  void Function(Execution e)? onReviewed;

  /// Where the owner opens the Approval Center (named in reports).
  String? approvalCenterUrl;

  /// The continuation pass: after a review or an owner report it records
  /// why nothing runs, and launches a published plan the reviewer's run
  /// left unlaunched.
  ContinuationReconciler? reconciler;

  /// The authoritative project summary (the Monitor reads the same one).
  ProjectSummaries? summaries;

  /// The owner-facing notice of an open decision: what to post in the
  /// Work chat so the owner can act on it.
  Map<String, Object?> _ownerNotice(Map<String, Object?> d) {
    final c = OwnerDecisionCenter(
      autonomy!.decisions!,
      approvalCenterUrl: approvalCenterUrl,
    );
    final p = c.present(d);
    return {
      'project': p['project'],
      'project_name': p['project_name'],
      'decision_id': p['id'],
      'title': p['title'],
      'kind': p['category'],
      'urgency': (d['blocks'] as List?)?.isNotEmpty == true
          ? 'blocks: ${p['dependent_work']}'
          : 'not urgent for unrelated work: ${p['dependent_work']}',
      'actions': [
        for (final a in (p['actions'] as List).cast<Map>()) a['label'],      ],
      'approval_center_url': approvalCenterUrl,
      'report':
          'Post this to the owner in the Work chat (project, title, '
          'decision id, what it blocks, the actions and the Approval Center '
          'link) and record it with record_owner_report including '
          'decision_id. Unrelated work continues; the decision stays pending '
          'until the owner acts (Approval Center or submit_owner_decision '
          'with their words).',
    };
  }

  final ReviewService service;

  static const names = {
    'get_execution_summary',
    'get_execution_events',
    'get_code_changes',
    'get_test_evidence',
    'get_error_report',
    'get_project_file',
    'get_review_evidence',
    'set_review_status',
    'amend_review_architecture_hold',
    'reconcile_execution_evidence',
    'explain_evidence',
    'reconcile_approval_authorization',
    'get_pending_handoff',
    'get_completion_event',
    'record_owner_report',
    'get_project_summary',
  };

  /// Every top-level argument propose_next_assignment accepts, so a saved draft carries nothing it would refuse.
  static Set<String> get proposeArguments => SavedProposals.argumentNames;

  late final HandoffService? handoff =
      service.completions == null || service.batches == null
      ? null
      : HandoffService(
          service.manager,
          service.completions!,
          service.batches!,
          automation: automation,
          autonomy: autonomy,
        );

  List<Map<String, Object?>> definitions(
    Map<String, Object?> projectProp,
    List<Object?> security,
  ) {
    final exec = {
      'execution_id': {
        'type': 'string',
        'description':
            'Execution id. Defaults to the project\'s latest execution.',
      },
      'project': projectProp,
    };
    Map<String, Object?> tool(
      String name,
      String title,
      String description,
      Map<String, Object?> props, {
      List<String> required = const [],
      bool readOnly = true,
    }) => {
      'name': name,
      'title': title,
      'description': description,
      'inputSchema': {
        'type': 'object',
        'properties': props,
        if (required.isNotEmpty) 'required': required,
        'additionalProperties': false,
      },
      'annotations': {
        'title': title,
        'readOnlyHint': readOnly,
        'destructiveHint': false,
        'idempotentHint': true,
        'openWorldHint': false,
      },
      'securitySchemes': security,
    };

    return [
      tool(
        'get_project_summary',
        'Current project summary for the owner',
        'The one authoritative, current picture of a project, built from '
            'the Bridge\'s durable records at this moment (the Monitor shows '
            'the same): the running execution and its objective, the latest '
            'completed one and its independent review, the successor, the '
            'latest outcome as four separate facts (execution succeeded, '
            'review accepted, acceptance met, application code changed), '
            'the last functional improvement, the latest measured result, '
            'outstanding risks, the automation state and exactly why '
            'nothing runs, the next planned step, and the owner decisions '
            'with what each blocks. owner_report is a concise report of that '
            'state: base every owner report on it (read it after launching '
            'a successor), never on an earlier snapshot. Read-only.',
        {
          'project': {'type': 'string'},
        },
        required: ['project'],
      ),
      tool(
        'record_owner_report',
        'Record the owner report',
        'After an event-triggered (MCP Events) run has posted its owner-facing '
            'report in its own Work chat (review decision, verified results, '
            'remaining errors, the approval request with its decision id when '
            'one is needed, and whether a successor launched), record that '
            'here, once. This only records your statement: it is not a '
            'confirmation that the owner saw it, and it never changes a review. '
            'It marks your run as finished: a planned, authorized next '
            'assignment you did not launch is then launched by the Bridge '
            '(one successor per predecessor), and the result carries the '
            'project summary as observed after that: if it differs from what '
            'you posted (a successor started, a decision changed), post its '
            'owner_report as a short correction. Repeating it changes nothing. '
            'A report alone does not finish post-review planning. Publish a complete proposal first, '
            'or set next_action=goal_completed|blocked|stopped|experiment_closed with next_action_reason and expected_review_at. experiment_closed closes a bounded experiment that RAN and was rejected (a valid_rejected_experiment disposition must exist): the candidate is stopped, acceptance stays false, no inference or successor is created, and the broader objective stays unresolved; it is never goal_completed. '
            'blocked needs an actual open decision_id; stopped needs actual owner stop/pause or a completed batch. '
            'Never invent a goal-completion declaration just to end a review task.',
        {
          'execution_id': {'type': 'string'},
          'summary': {'type': 'string', 'minLength': 20, 'maxLength': 2000},
          'decision_id': {'type': 'string'},
          'successor_execution_id': {'type': 'string'},
          'report_status': {'type': 'string', 'enum': ['posted', 'failed'], 'description': 'Default posted. Use failed when you could not post (or could not confirm posting) the owner report in this conversation: give failure_reason. A failed report is recorded as such, never as a report; it changes no review, approves nothing and starts nothing, and the report stays pending so a later run can post it.'},
          'failure_reason': {'type': 'string', 'minLength': 10, 'maxLength': 500},
          'engineering_outcome': {'type':'string','enum':['valid_rejected_experiment'],'description':'Append an independent disposition to the exact historical review, without changing the review or acceptance_met. valid_rejected_experiment: an experiment that RAN and was rejected. Requires hypothesis_id, candidate_disposition and expected_review_at; finalized evidence/passing checks and preserved production state are verified. Never use it to hide an actual defect (record needs_correction).'},
          'hypothesis_id': {'type':'string'},
          'candidate_disposition': {'type':'string','enum':['reverted','isolated']},
          'next_action': {'type':'string','enum':['goal_completed','blocked','stopped','experiment_closed']},
          'next_action_reason': {'type':'string','minLength':20},
          'expected_review_at': {'type':'string','description':'The exact version of the stored independent review (its review.at, for example 2026-11-05T00:18:02.712292Z, with all fractional digits). Required with engineering_outcome and with next_action. It is shown as review.at in get_completion_event and the set_review_status result, and the handoff instructions state it that ask for the disposition. A wrong or older value is refused with the current one named.'},
        },
        required: ['execution_id', 'summary'],
        readOnly: false,
      ),
      tool(
        'get_completion_event',
        'Completion event (handoff contract)',
        'Everything needed to act on a finished execution, by event_id '
            '(from a GitHub completion notification or get_pending_handoff) '
            'or execution_id: completion state and exit code, verified '
            'changed files, tests actually executed with results, errors '
            'and permission denials, STATUS.md update, required human '
            'intervention, and the next allowed action. event.duplicate '
            'only says this event was fetched before (by any ChatGPT path); '
            'it is neither a review nor a continuation decision. Whether a '
            'successor may start comes only from next.action '
            '(get_pending_handoff); follows_execution_id refuses a second '
            'successor. Read-only (the fetch is recorded as an '
            'acknowledgement).',
        {
          ...exec,
          'event_id': {
            'type': 'string',
            'description': 'e.g. evt-exec_20261023_150144_5908d4',
          },
        },
      ),
      tool(
        'get_pending_handoff',
        'What should ChatGPT do next?',
        'The handoff check: is Claude Code still working, has an execution '
            'finished that you have not reviewed, may the next cycle of an '
            'approved batch start, or does something need the user? Returns '
            'one action (wait, review, start_next_cycle, '
            'start_correction_cycle, propose_next, complete_review_disposition, needs_user, blocked, paused, '
            'stopped, none) with instructions. Cheap and read-only; '
            'designed to be called by a ChatGPT scheduled task inside this '
            'conversation (pass source="scheduled_task"). A review answer '
            'also claims that review for the caller\'s path and returns a '
            'review_token for set_review_status, so the local Chrome '
            'handoff and a scheduled task never review the same execution '
            'at once; the other path gets wait. Claims never expire; a path '
            'that shows no progress between two checks of the other path '
            'hands over (its token then stops working). A claim is not a '
            'review: only set_review_status counts.',
        {
          'project': projectProp,
          'source': {
            'type': 'string',
            'enum': handoffSources,
            'default': 'conversation',
          },
        },
      ),
      tool(
        'get_execution_summary',
        'Execution summary (verified vs claimed)',
        'Compact overview of one Claude Code execution: state, times, '
            'authentication method, exit code, changed files, verified test '
            'outcomes, classified error counts, STATUS.md headline, remaining '
            'known issues, ChatGPT review status, and finished executions '
            'still awaiting review. Bridge-verified facts and Claude Code\'s '
            'claims are in separate sections. Read-only; no logs by default.',
        exec,
      ),
      tool(
        'get_execution_events',
        'Execution events (paged)',
        'Structured events of an execution with stable ids (ev_<seq>): tool '
            'calls with results, file edits, shell commands, test runs, '
            'errors, permission denials, subagent steps and finalization. '
            'Filter by type, severity and time; page with after_seq. Pass '
            'event_id for one event with its full (redacted) output. Read-only.',
        {
          ...exec,
          'after_seq': {
            'type': 'integer',
            'minimum': 0,
            'description':
                'Only events after this seq (cursor from next_after_seq).',
          },
          'types': {
            'type': 'array',
            'items': {'type': 'string', 'enum': reviewEventTypes},
          },
          'min_severity': {
            'type': 'string',
            'enum': ['info', 'warning', 'error'],
          },
          'since': {'type': 'string', 'description': 'ISO-8601 start time.'},
          'until': {'type': 'string', 'description': 'ISO-8601 end time.'},
          'limit': {
            'type': 'integer',
            'minimum': 1,
            'maximum': maxEventsPerPage,
            'default': 50,
          },
          'latest': {
            'type': 'boolean',
            'description':
                'Return the most recent matching events instead of the first.',
          },
          'include_output': {'type': 'boolean', 'default': true},
          'event_id': {
            'type': 'string',
            'description': 'One event, e.g. ev_4200.',
          },
          'output_offset': {
            'type': 'integer',
            'minimum': 0,
            'description':
                'Character offset when paging one event\'s full output.',
          },
        },
      ),
      tool(
        'get_code_changes',
        'Task-scoped code changes',
        'Exactly what this execution changed, from the bridge\'s own '
            'before/after working-tree snapshots (older uncommitted changes '
            'are excluded). view="files" lists files with line counts '
            '(filter by prefixes or change); view="diff" returns the diff of '
            'path(s), paged with offset; view="content" returns a changed '
            'file before or after the task, by line range or symbol '
            '(class/function). Read-only.',
        {
          ...exec,
          'view': {
            'type': 'string',
            'enum': ['files', 'diff', 'content'],
            'default': 'files',
          },
          'path': {'type': 'string'},
          'paths': {
            'type': 'array',
            'items': {'type': 'string'},
            'maxItems': 50,
          },
          'prefixes': {
            'type': 'array',
            'items': {'type': 'string'},
            'description': 'File groups, e.g. ["lib/data/", "test/"].',
          },
          'change': {
            'type': 'string',
            'enum': ['created', 'modified', 'deleted'],
          },
          'version': {
            'type': 'string',
            'enum': ['before', 'after'],
            'default': 'after',
          },
          'start_line': {'type': 'integer', 'minimum': 1},
          'end_line': {'type': 'integer', 'minimum': 1},
          'symbol': {
            'type': 'string',
            'description': 'Class, function or method name.',
          },
          'offset': {'type': 'integer', 'minimum': 0},
        },
      ),
      tool(
        'get_test_evidence',
        'Verified test evidence',
        'Every test, analyze, format and build run observed in the execution '
            'with the actual exit status, the verified outcome and its basis '
            '(a pipeline exiting 0 is never a pass), pass/fail/skip counts, '
            'duration, the JSON report used, baseline comparison, and whether '
            'the evidence came from this task or a reused report. Pass '
            'event_id for one run\'s failing tests with errors and stack '
            'traces. Never re-runs tests. Read-only.',
        {
          ...exec,
          'kind': {
            'type': 'string',
            'enum': ['test', 'validate', 'build'],
          },
          'status': {
            'type': 'string',
            'enum': [
              'passed',
              'failed',
              'unknown',
              'command_error',
              'cancelled',
            ],
          },
          'event_id': {'type': 'string'},
        },
      ),
      tool(
        'get_error_report',
        'Classified error report',
        'All problems of an execution (tool errors, shell failures, '
            'permission denials, analyzer/test/build failures, exceptions, '
            'authentication failures, interruptions, timeouts), each '
            'classified as active_unresolved, corrected_and_verified, '
            'expected_safety_restriction, known_baseline or unverified with '
            'its supporting evidence. Nothing counts as resolved because '
            'Claude Code says so. Read-only.',
        {
          ...exec,
          'classification': {'type': 'string', 'enum': errorClassifications},
          'category': {'type': 'string', 'enum': errorCategories},
        },
      ),
      tool(
        'get_project_file',
        'Read a project source file',
        'Read-only, bounded view of a file (or directory listing) inside a '
            'configured project: line ranges (up to $maxLinesPerRead lines), a '
            'symbol\'s declaration, or a literal-text search. Credentials, '
            '.git, git-ignored, binary and out-of-project files are refused; '
            'content is redacted.',
        {
          'project': projectProp,
          'path': {
            'type': 'string',
            'description':
                'Project-relative path ("." lists the project root).',
          },
          'start_line': {'type': 'integer', 'minimum': 1},
          'end_line': {'type': 'integer', 'minimum': 1},
          'symbol': {'type': 'string'},
          'find': {
            'type': 'string',
            'description': 'Literal text to locate (line numbers).',
          },
        },
        required: ['path'],
      ),
      tool(
        'get_review_evidence',
        'Evidence for an engineering review',
        'Evidence for the standard review questions: what changed, why '
            'Claude says it changed it (claims), implementation files, tests '
            'that actually ran, what failed, what was resolved with '
            'verification, what was not tested, architecture watch paths '
            'touched, STATUS.md consistency, and whether the evidence is '
            'complete. The bridge reports evidence only; it never approves '
            'work. Read-only.',
        exec,
      ),
      tool('reconcile_approval_authorization','Reconcile recorded assignment authorization dependencies',
        'Authenticated local CLI only. Preview and audit exact existing proposal/grant/decision linkage without another owner approval. Apply reuses only the exact recorded scope, then asks the supported continuation reconciler to launch if every gate permits it.',
        {'project':{'type':'string'},'proposal_id':{'type':'string'},'authorization_id':{'type':'string'},'apply':{'type':'boolean'},'preview_identity':{'type':'string'},'audit_id':{'type':'string'}},required:['project','proposal_id','authorization_id'],readOnly:false),
      tool('reconcile_execution_evidence','Preview or apply retained evidence reconciliation',
        'Any authenticated caller (ChatGPT over OAuth, or the local CLI); an unauthenticated request is refused. apply=false (the default) is a read-only preview of the evidence-supported derived classifications re-read from the retained evidence; it writes nothing. apply=true needs the exact preview_identity, a reconciliation_id and an evidence-based reason of at least 20 characters, and the audit records who applied it. Reconciliation also happens automatically when the classifier improves. It never changes the review or its acceptance, grants permission, approves a proposal or launches work; an empty preview (changes={}) means the derived facts already match the evidence, and does not classify an unmet-acceptance review by itself. Optional record_rejected_experiment {hypothesis_id, candidate_disposition} appends the evidence-gated valid_rejected_experiment disposition (an experiment that ran) in the same audited step; Only when the stored review is reviewed with acceptance_met false and every gate of that disposition passes. Optional verification_successor {execution_id, bindings:[{original_event_id, replacement_event_ids}]} lets the finished successor launched from this execution\'s review to verify its open items supply that evidence: each replacement must be a check the Bridge verified as passed in the successor (a wrapped pipeline or compound command never counts), the replacements must be the original command exactly or exactly its plain-form segments, and the successor must not have changed the inputs the original names. Each binding is verified independently; the preview lists its verdict and the blockers that remain, and apply records only verified bindings (audited, re-verified on every classification).',
        {...exec,'verification_successor':{'type':'object','properties':{'execution_id':{'type':'string'},'bindings':{'type':'array','items':{'type':'object','properties':{'original_event_id':{'type':'string','description':'The open item of this execution (ev_N, or ev_N/step for a retained validator step).'},'replacement_event_ids':{'type':'array','items':{'type':'string'},'description':'The successor check(s) that re-ran it: the identical command, or one per plain-form segment.'}},'required':['original_event_id','replacement_event_ids']}}},'required':['execution_id','bindings']},'apply':{'type':'boolean'},'preview_identity':{'type':'string'},'reconciliation_id':{'type':'string'},'reason':{'type':'string'},'record_rejected_experiment':{'type':'object','properties':{'hypothesis_id':{'type':'string'},'candidate_disposition':{'type':'string','enum':['reverted','isolated']}}}},required:['execution_id'],readOnly:false),
      tool('explain_evidence','Bind a recorded problem to retained supporting evidence',
        'Any authenticated caller (ChatGPT over OAuth, or the local CLI); never a review token. Records an audited explanation of ONE exact problem of a finished execution, verified by the Bridge from retained artifacts at record time and re-verified every time it is applied (a changed or missing artifact makes it lapse and the problem blocks again). It never rewrites raw history, never suppresses a verified failure, and rejects any assertion the retained evidence does not support. kind=baseline_unchanged: target {event_id, step} is a failed validator whose complete output was retained in a file (its exit status in the file or in its own exit-status file, as the Bridge verified it); baseline.path is a retained output of the same command written BEFORE this execution started whose failure signature is identical, and the execution changed none of the files the failure names. The baseline\'s status comes from its exit-status line, from baseline.exit_path (its separate exit-status file, also written before), or, when it has neither, from the target itself if the baseline is byte-for-byte the target\'s complete failing output. kind=baseline_findings_unchanged: target {event_id} is a plain project guard (dart run tool/X.dart) that exited non-zero, or target {event_id, step} the same guard run as a retained step (output and exit status in files); baseline.path is an earlier retained findings file with line-for-line the same findings, over files the execution did not change. kind=exploratory_superseded: target {event_id} is a failed inline script that crashed in its own code (not a project check): read-only, or one whose traceback shows it stopped before every line that could write (the lines it ran hold no write, no dynamic code and only standard-library imports); its shell may only make directories inside the project. supporting_event_ids are LATER checks the Bridge verified as passed, and supporting_artifacts are retained artifacts written in the execution that record consuming the inputs the script read. kind=exploratory_superseded also accepts a read-only jq inspection (variables, jq, sort, wc, comm and similar tools writing only under /tmp) whose jq filter failed with jq\'s own error. kind=superseded_probe: target {event_id} is a failed or unverifiable run of a deliberate pre-fix probe test; probe {path, source, before_fix_log} names the removed probe file, its retained source and the retained all-red log; coverage pairs EVERY probe case exactly once with {regression: {file, test}}; supporting_event_ids are later Bridge-verified passing runs covering those files and supporting_artifacts their retained complete logs. The Bridge verifies existence, execution, nothing edited afterwards and no later failure, but the pairing itself stays the caller\'s assertion. kind=superseded_artifact_command: target {event_id} is a shell command that was meant to write ONE report file and that the shell refused to parse (its whole output is shell parse diagnostics, for example a function name colliding with an alias), so none of it ran; replacement {event_id} is a LATER successful command that wrote the same artifact {path}. The Bridge requires both commands to be understood read-only tools (hashing, jq, cat and similar) with exactly one output redirection to that file; every input the failed command read must be read by the replacement; the report must be valid JSON written inside the execution after the failure and must record the current sha256 of every input; and nothing after the replacement may write, move, remove or fail on those files. An exit code alone proves nothing. Preview shows the verified facts or the exact missing fact. Failed project checks, tests with real failures, contradictory results and any other error shape cannot be explained; fix and re-run them. Preview with apply=false (default) to see exactly what the Bridge verifies; apply=true records it.',
        {...exec,'kind':{'type':'string','enum':explanationKinds},'target':{'type':'object','properties':{'event_id':{'type':'string'},'step':{'type':'string'}},'required':['event_id']},'baseline':{'type':'object','properties':{'path':{'type':'string'},'exit_path':{'type':'string','description':'baseline_unchanged: the baseline output\'s separate exit-status file (a single integer), written before this execution, when the output has no exit-status line.'},'paths':{'type':'array','items':{'type':'string'},'description':'Several retained baseline reports (baseline_report_unchanged) when separate baseline runs demonstrated the failures; every report must be complete and written before this execution.'}}},'probe':{'type':'object','properties':{'path':{'type':'string'},'source':{'type':'string'},'before_fix_log':{'type':'string'}}},'coverage':{'type':'array','items':{'type':'object','properties':{'probe_case':{'type':'string'},'regression':{'type':'object','properties':{'file':{'type':'string'},'test':{'type':'string'}},'required':['file','test']}},'required':['probe_case','regression']}},'replacement':{'type':'object','description':'superseded_artifact_command: the later successful command that wrote the artifact.','properties':{'event_id':{'type':'string'}},'required':['event_id']},'artifact':{'type':'object','description':'superseded_artifact_command: the project-relative report both commands were meant to write.','properties':{'path':{'type':'string'}},'required':['path']},'supporting_event_ids':{'type':'array','items':{'type':'string'}},'supporting_artifacts':{'type':'array','items':{'type':'object','properties':{'path':{'type':'string'}},'required':['path']}},'reason':{'type':'string','description':'Why this explanation holds, at least 20 characters. It is recorded but never decisive: only verified facts count.'},'explanation_id':{'type':'string','description':'Optional stable id; repeating the same id with the same request is a no-op.'},'apply':{'type':'boolean'}},required:['execution_id','kind','target','reason'],readOnly:false),
      tool('amend_review_architecture_hold','Amend a mistaken documentation review hold',
        'Local authenticated CLI only. Audited compare-and-swap amendment of architecture_concerns on an exact documentation-only needs_correction review; preserves status, failed acceptance and every issue. Does not grant owner approval. Existing proposal and continuation gates remain in force.',
        {...exec,'expected_review_at':{'type':'string'},'expected_review_identity':{'type':'string'},'expected_generation':{'type':'integer'},'amendment_id':{'type':'string'},'reason':{'type':'string'}},required:['execution_id','expected_review_at','expected_review_identity','expected_generation','amendment_id','reason'],readOnly:false),
      tool(
        'set_review_status',
        'Record ChatGPT review decision',
        'Record your review decision for a finished execution: reviewed or '
            'needs_correction (or back to not_reviewed), an optional short '
            'note, and whether functional acceptance was met and whether you '
            'have architecture concerns. Use needs_correction (with '
            'open_issues) for correctable engineering failures; with '
            'persistent autonomous development that allows one corrective '
            'cycle. Set user_decision_required only for what truly needs '
            'the user. A review is final once a corrective cycle started on '
            'it; earlier decisions are kept in review_history. Changes only the bridge\'s review '
            'metadata (shown on the dashboard; used by approved batches). '
            'Never changes the project or starts work.',
        {
          'execution_id': {'type': 'string'},
          'status': {'type': 'string', 'enum': reviewStatuses},
          'note': {'type': 'string', 'maxLength': 2000},
          'acceptance_met': {'type': 'boolean'},
          'architecture_concerns': {'type': 'boolean'},
          'user_decision_required': {
            'type': 'boolean',
            'description':
                'True when continuing needs the user: a protected operation '
                'that cannot be excluded, an architecture decision, or an '
                'domain source or rules interpretation. Correctable '
                'engineering failures (failing tests, regressions, unmet '
                'criteria) are needs_correction without this flag. Never '
                'for routine development operations the owner authorized '
                'permanently: ${routineOperations.values.map((r) => r.label).join('; ')}.',
          },
          'decision_kind': {
            'type': 'string',
            'enum': ['protected_operation', 'judgment'],
            'description':
                'With user_decision_required: protected_operation (resolved '
                'only by an owner-authorized plan that completes) or judgment '
                '(architecture or domain interpretation, resolved by the user\'s '
                'own recorded decision).',
          },
          'decision_operation': {
            'type': 'string',
            'maxLength': 500,
            'description':
                'With user_decision_required: the exact operation and scope '
                'the user must decide or authorize.',
          },
          'decision_summary': {
            'type':'object',
            'description':'Owner-facing wording, separate from raw engineering evidence. Use complete sentences and normal spacing; never compress words to fit a review note. State why a decision is needed, what the evidence supports and what remains unproven. Option IDs must match the alternatives in decision_operation; these fields never create actions or grant authority.',
            'properties': {
              'title':{'type':'string','description':'A specific, readable title naming the project and the question, not the review note.'},
              'explanation':{'type':'string','description':'What happened and why a decision is needed.'},
              'evidence':{'type':'array','items':{'type':'string'},'description':'Concise observed facts only. Put opinions in recommendation.'},
              'recommendation':{'type':'object','description':'The reviewer\'s recommendation, shown apart from verified facts.','properties':{'text':{'type':'string'},'option_id':{'type':'string','description':'An option id from decision_operation, if the recommendation is one of them.'}}},
              'options':{'type':'array','items':{'type':'object','properties':{
                'id':{'type':'string'},'title':{'type':'string'},
                'description':{'type':'string'},'button_label':{'type':'string','description':'States the actual consequence; avoid double negatives.'},
                'consequence':{'type':'string','description':'What happens if the owner picks this option.'},
                'authorizes':{'type':'string','description':'Exactly what this option authorizes; say so if it authorizes nothing.'},
              }}},
              'blocked':{'type':'string','description':'What remains blocked until this is decided.'},
              'may_continue':{'type':'string','description':'What may continue independently.'},
              'references':{'type':'array','items':{'type':'object','properties':{'label':{'type':'string'},'kind':{'type':'string','description':'assignment, results, review or execution'},'id':{'type':'string'}}}},
              'separate_issues':{'type':'array','description':'Problems the owner should know about that are NOT part of this choice (for example a Bridge bookkeeping defect). Never bundle them into an option.','items':{'type':'object','properties':{'title':{'type':'string'},'text':{'type':'string'}}}},
            },
          },
          'decision_blocks': {
            'type': 'array',
            'items': {
              'type': 'string',
              'enum': protectedCategories.keys.toList(),
            },
            'description':
                'With user_decision_required: the protected operations the '
                'decision gates (${protectedCategories.entries.map((e) => '${e.key} = ${e.value}').join('; ')}). '
                'It then blocks only assignments that perform them or name '
                'it in depends_on_decisions; independent work continues.',
          },
          'review_token': {
            'type': 'integer',
            'description':
                'The review_token from get_pending_handoff or the handoff '
                'message. A decision with an outdated token (the review was '
                'taken over or already decided) is rejected and nothing is '
                'recorded.',
          },
          'open_issues': {
            'type': 'array',
            'items': {'type': 'string', 'maxLength': 300},
            'maxItems': 20,
            'description':
                'The problems that remain (with needs_correction): carried '
                'into the corrective cycle and used to measure its progress.',
          },
        },
        required: ['execution_id', 'status'],
        readOnly: false,
      ),
    ];
  }

  /// The project summary with the current reading of the head execution's evidence, so it agrees with the Monitor and with
  /// get_test_evidence; completion-snapshot counts inside it are labelled history.
  Future<Map<String, Object?>> _projectSummary(ProjectSummaries s, String projectId) async {
    final head = s.headOf(projectId);
    final now = head == null || isActive(head.state) ? null : await service.monitor.currentEvidence(head);
    return {
      ...s.summary(projectId, currentEvidence: now),
      'evidence_followup': head == null ? null : await service.monitor.evidenceFollowupState(head),
    };
  }

  Future<ToolOutput> call(
    String name,
    Map<String, Object?> args, {
    required Execution Function(Map<String, Object?> args) execution,
    required ProjectConfig Function(Map<String, Object?> args) project,
    required T? Function<T>(Map<String, Object?> args, String key) arg,
    Map<String,Object?> caller=const {},
  }) async {
    if (name == 'get_completion_event') {
      return _completionEvent(args, execution, arg);
    }
    if (name == 'get_pending_handoff' && project(args).governance == Governance.simple) {
      // Simple governance: informational only, never a gate.
      final p = project(args);
      final active = service.manager.activeFor(p.id);
      // A cancelled run has no review obligation; anything else finished and not yet reviewed is reported.
      final finished = service.manager
          .recent(p.id, limit: 20)
          .where((x) => !isActive(x.state) && x.state != ExecutionState.cancelled)
          .firstOrNull;
      final status = (finished == null ? null : service.completions?.read(finished)?['review'] as Map?)?['status'];
      final reviewed = finished == null || status == 'reviewed' || status == 'needs_correction';
      final action = active != null
          ? 'running'
          : finished != null && !reviewed
          ? 'finished_unreviewed'
          : 'idle';
      final d = <String, Object?>{
        'project': p.id,
        'governance': 'simple',
        'action': action,
        'blocking': false,
        'execution_id': ?(active ?? (action == 'finished_unreviewed' ? finished : null))?.id,
        'instructions': switch (action) {
          'running' => 'A task is running; check it with get_task_result. Nothing else can start until it finishes.',
          'finished_unreviewed' =>
            'The latest execution finished and has no recorded review. Reviewing it is optional; any next task can start now.',
          _ => 'Nothing is running; any next task can start now.',
        },
      };
      d['review_token'] = null;
      d['review_token_reason'] = 'Simple governance: reviewing is optional and takes no claim, so no review_token exists; set_review_status needs none.';
      if (summaries case final s?) d['project_summary'] = await _projectSummary(s, p.id);
      return _out('Handoff — ${p.name}: $action', d, {'project': p.id, 'action': action});
    }
    if (name == 'get_pending_handoff') {
      final h = handoff;
      if (h == null) throw ToolError('Handoff tracking is not enabled.');
      final p = project(args);
      final d = await h.pending(
        p.id,
        source: arg<String>(args, 'source') ?? 'conversation',
      );
      final open = autonomy?.decisions?.open(p.id) ?? const [];
      if (open.isNotEmpty) {
        // Unresolved owner decisions stay in every report until resolved.
        d['owner_decisions'] = {
          'pending': [
            for (final x in open)
              {
                'id': x['id'],
                'title': OwnerDecisionCenter.decisionTitle(
                  '${x['operation'] ?? ''}',
                ),
                'kind': OwnerDecisionCenter.category(x),
                'state': x['state'],
              },
          ],
          'approval_center_url': approvalCenterUrl,
          'note':
              'Mention these unresolved owner decisions briefly in your '
              'report; the owner acts on them in the Approval Center or '
              'here with their own words (submit_owner_decision).',
        };
      }
      // Saved propose_next_assignment arguments, from the Bridge's own store and only while bound to this project's
      // current predecessor and its review (never a caller-named file).
      final saved = await automation?.savedProposal(p.id);
      if (saved != null) {
        d['saved_proposal'] = saved;
        if (saved['state'] == 'ready' && d['instructions'] is String) {
          d['instructions'] = '${d['instructions']} A saved proposal for ${saved['follows_execution_id']} is ready in saved_proposal: publish exactly its arguments with propose_next_assignment if it is the next step (show the user the complete assignment first); the owner approves in the Monitor.';
        }
      }
      // The fenced review token as its own field (it also sits inside review_coordination): never only in prose.
      final token = (d['review_coordination'] as Map?)?['review_token'];
      d['review_token'] = token;
      if (token == null && (d['action'] == 'review' || d['action'] == 'finished_unreviewed')) {
        d['review_token_reason'] = (d['review_coordination'] as Map?)?['wait'] ??
            (arg<String>(args, 'source') == 'github_event'
                ? 'No claim was taken: call again with source "mcp_event" or "github_event" to claim this review and receive its token.'
                : 'This call did not take the review claim, so no review_token was issued; see instructions for who reviews.');
      }
      // The current project picture every report is based on.
      if (summaries case final s?) d['project_summary'] = await _projectSummary(s, p.id);
      return _out('Handoff — ${p.name}: ${d['action']}', d, {
        'project': p.id,
        'action': d['action'],
      });
    }
    if (name == 'get_project_summary') {
      final p = project(args);
      final s = summaries;
      if (s == null) throw ToolError('Project summaries are not enabled.');
      final d = await _projectSummary(s, p.id);
      return _out('${p.name}: ${d['headline']}', d, {
        'project': p.id,
        'headline': d['headline'],
      });
    }
    if (name == 'get_project_file') {
      final p = project(args);
      final path = arg<String>(args, 'path');
      if (path == null) throw ToolError('"path" is required.');
      final d = await service.projectFile(
        p,
        path,
        startLine: arg<int>(args, 'start_line'),
        endLine: arg<int>(args, 'end_line'),
        symbol: arg<String>(args, 'symbol'),
        find: arg<String>(args, 'find'),
      );
      return _out('${p.name}: ${d['path']}', d, {'project': p.id});
    }
    if(name=='reconcile_approval_authorization'){
      if(caller['authenticated']!=true||caller['oauth_client_id']!='local-cli')throw ToolError('Use the authenticated local approval reconciliation CLI.');
      final p=project(args),decisions=autonomy?.decisions;
      if(decisions==null)throw ToolError('Decision tracking is unavailable.');
      final proposal=arg<String>(args,'proposal_id'),authorization=arg<String>(args,'authorization_id');
      if(proposal==null||authorization==null)throw ToolError('Exact proposal and existing authorization identities are required.');
      try{
        if(args['apply']!=true){final preview=decisions.previewAssignmentAuthorization(p.id,proposal,authorization);return _out('Recorded authorization linkage preview',preview,{});}
        final expected=arg<String>(args,'preview_identity'),id=arg<String>(args,'audit_id');if(expected==null||id==null)throw StateError('The exact preview identity and audit id are required.');
        final linked=decisions.linkAssignmentAuthorization(p.id,proposal,authorization,expectedPreview:expected,auditId:id,caller:caller);
        final state=await reconciler?.reconcile(p.id,trigger:'recorded_owner_approval_linkage');
        return _out('Recorded authorization reconciled through normal continuation policy.',{...linked,'continuation':state,'project_summary':summaries?.summary(p.id)},{});
      }on StateError catch(error){throw ToolError(error.message);}
    }
    final e = execution(args);
    if(name=='explain_evidence'){
      if(caller['authenticated']!=true||args.containsKey('review_token'))throw ToolError('Evidence explanation needs an authenticated caller and never uses a review token.');
      final store=service.completions;if(store==null)throw ToolError('Completion tracking is unavailable.');
      final project=service.manager.config.project(e.projectId);if(project==null)throw ToolError('The project is no longer configured.');
      final kind=arg<String>(args,'kind')??'',reason=(arg<String>(args,'reason')??'').trim();
      final target=args['target'];
      if(target is! Map||'${target['event_id'] ?? ''}'.isEmpty)throw ToolError('target.event_id names the exact problem to explain.');
      if(reason.length<20)throw ToolError('reason (at least 20 characters) is required; it is recorded but only verified facts decide.');
      final draft=<String,Object?>{'execution_id':e.id,'kind':kind,'target':{'event_id':'${target['event_id']}','step':?target['step']},
        if(args['baseline'] is Map)'baseline':{'path':(args['baseline'] as Map)['path'],'exit_path':?(args['baseline'] as Map)['exit_path'],'paths':?(args['baseline'] as Map)['paths']},
        if(args['replacement'] is Map)'replacement':{'event_id':'${(args['replacement'] as Map)['event_id']}'},
        if(args['artifact'] is Map)'artifact':{'path':'${(args['artifact'] as Map)['path']}'},
        if(args['probe'] is Map)'probe':{for(final k in const ['path','source','before_fix_log'])k:(args['probe'] as Map)[k]},
        if(args['coverage'] is List)'coverage':[for(final c in (args['coverage'] as List).whereType<Map>())<String,Object?>{'probe_case':c['probe_case'],'regression':{'file':(c['regression'] as Map?)?['file'],'test':(c['regression'] as Map?)?['test']}}],
        if(args['supporting_event_ids'] is List)'supporting_event_ids':[for(final id in args['supporting_event_ids'] as List)'$id'],
        if(args['supporting_artifacts'] is List)'supporting_artifacts':[for(final a in (args['supporting_artifacts'] as List).whereType<Map>())<String,Object?>{'path':a['path']}],
        'reason':reason};
      final facts=await service.facts(e,compare:false);
      final verdict=verifyExplanation(e,project.path,draft,facts.checks,service.index(e));
      if(verdict['valid']!=true)throw ToolError('The retained evidence does not support this explanation: ${(verdict['problems'] as List).join(' ')} Nothing was recorded.');
      if(args['apply']!=true)return _out('Explanation verified (preview; not recorded)',{'execution_id':e.id,'verified':true,'facts':verdict['facts'],'recorded':false,'next':'Repeat with apply=true to record it.'},{});
      final id=arg<String>(args,'explanation_id')??'expl-${DateTime.now().toUtc().microsecondsSinceEpoch}';
      final record={...draft,'id':id,'recorded_at':DateTime.now().toUtc().toIso8601String(),'by':'${caller['oauth_client_id'] ?? caller['channel'] ?? 'authenticated caller'}','facts':verdict['facts']};
      final stored=appendExplanationOnce(e,record,(x)=>x['kind']==kind&&jsonEncode((x['target'] as Map))==jsonEncode(draft['target'])&&x['baseline']?.toString()==draft['baseline']?.toString()&&jsonEncode(x['probe'])==jsonEncode(draft['probe'])&&jsonEncode(x['coverage'])==jsonEncode(draft['coverage'])&&jsonEncode(x['replacement'])==jsonEncode(draft['replacement'])&&jsonEncode(x['artifact'])==jsonEncode(draft['artifact']));
      if(!stored.added){return _out('Explanation already recorded.',{'execution_id':e.id,'explanation':stored.record,'unchanged':true},{});}
      await store.reclassify(e,force:true);
      return _out('Explanation recorded; the problem is re-evaluated from evidence. The review, its acceptance and all raw history are unchanged.',{'execution_id':e.id,'explanation':record,'verification':(store.read(e)?['verification'] as Map?)?['blockers'] ?? const [],'launch_state':'not_launched'},{});
    }
    if(name=='reconcile_execution_evidence'){
      if(caller['authenticated']!=true||args.containsKey('review_token'))throw ToolError('Evidence reconciliation needs an authenticated caller and never uses a review token; review tokens do not authorize derived-state repair.');
      final store=service.completions;if(store==null)throw ToolError('Completion tracking is unavailable.');
      final claims=ReviewClaims(service.manager.config.stateDir),record=store.read(e)??const <String,Object?>{};
      final id=arg<String>(args,'reconciliation_id');final reason=arg<String>(args,'reason')??'';
      final prior=(record['evidence_reconciliations'] as List? ?? const []).whereType<Map>().where((a)=>a['id']==id&&id!=null).firstOrNull;
      if(prior!=null){if(prior['preview_identity']!=args['preview_identity']||prior['reason']!=reason.trim()||!{Execution.reviewEvidenceIdentity(record),Execution.reviewEvidenceIdentity({...record}..remove('review_disposition'))}.contains(prior['result_identity']))throw ToolError('This reconciliation identity names a different request.');return _out('Evidence reconciliation already recorded.',{'audit':prior,'unchanged':true,'launch_state':'not_launched'},{});}
      try{
        final claim=claims.read(e.id);if(claim['state']!='reviewed')throw StateError('An independently recorded review is required; active reviewer ownership cannot be replaced.');
        // A linked verification successor's bindings are verified first, each on its own; only verified ones feed the
        // recomputed facts, and only they are recorded on apply.
        final linked=args['verification_successor'];
        Execution? successor;var runs=const <Execution>[];var detected=false;
        final reviewAt=(record['review'] as Map?)?['at'];
        if(linked!=null){
          if(linked is! Map||'${linked['execution_id'] ?? ''}'.isEmpty||linked['bindings']!=null&&linked['bindings'] is! List)throw StateError('verification_successor needs execution_id (and optional bindings).');
          successor=service.manager.get('${linked['execution_id']}');
          final moved=store.reconciliationMovedOn(e,successor:successor);if(moved!=null)throw StateError(moved);
          runs=[successor!];
        }else if(occupyingSuccessor(service.manager,e) case final occupying?){
          // A caller that does not name a run still gets the supported path when every run after this execution is one of
          // its verification runs (the linked verification successor and recorded evidence follow-ups); any other
          // successor keeps the existing refusal.
          final chain=verificationRuns(service.manager,e,reviewAt);
          final last=chain.runs.lastOrNull;
          final problem=last==null?store.reconciliationMovedOn(e,successor:occupying):store.reconciliationMovedOn(e,successor:last);
          if(problem!=null)throw StateError('Reconciliation requires the latest finished execution without an active task or occupying successor. ${(last??occupying).id} cannot supply evidence for ${e.id}: $problem');
          runs=chain.runs;successor=last;detected=true;
        }
        final rid=id??'preview';
        // Per open item: each run that covers it is verified, the latest attempt first; the first verified binding closes
        // it and every attempt's problems are kept, so an item stays open with its exact reasons.
        final verdicts=<Map<String,Object?>>[];
        final successorRecords=<Map<String,Object?>>[];
        if(runs.isNotEmpty){
          final given=linked is Map?linked['bindings'] as List?:null;
          final open=given!=null&&given.isNotEmpty?<String>[]:[...{for(final b in (((((await service.completionFacts(e,recordTesting:false))['verification'] as Map?)?['blockers'] as List?)??const []).whereType<Map>()))'${b['evidence_id']}${b['step']==null?'':'/${b['step']}'}'}];
          final perRun=<String,List<Map<String,Object?>>>{};
          for(final s in runs.reversed){
            final planned=followupLinkOf(e,s)?['items'];
            final List<Map<String,Object?>> bindings;
            if(given!=null&&given.isNotEmpty){
              bindings=[for(final b in given.whereType<Map>())<String,Object?>{'original_event_id':'${b['original_event_id'] ?? ''}','replacement_event_ids':[for(final r in (b['replacement_event_ids'] as List? ?? const []))'$r']}];
            }else{
              final items=[for(final i in open)if(planned is! List||planned.contains(i))i];
              if(items.isEmpty)continue;
              bindings=await service.monitor.deriveSuccessorBindings(e,s,items);
            }
            perRun[s.id]=await service.monitor.verifySuccessorCandidates(e,[{'id':runs.length==1?rid:'$rid:${s.id}','successor_execution_id':s.id,'bindings':bindings}]);
          }
          final items=given!=null&&given.isNotEmpty?[for(final b in given.whereType<Map>())'${b['original_event_id'] ?? ''}']:open;
          for(final item in items){
            final attempts=[for(final s in runs.reversed)for(final v in perRun[s.id]??const <Map<String,Object?>>[])if(v['original_event_id']==item)v];
            if(attempts.isEmpty){
              verdicts.add({'original_event_id':item,'replacement_event_ids':const <String>[],'valid':false,'problems':['No verification run of ${e.id} was planned to re-run $item.'],'facts':const {}});
              continue;
            }
            final chosen=attempts.where((v)=>v['valid']==true).firstOrNull??attempts.first;
            verdicts.add({...chosen,if(attempts.length>1)'attempts':[for(final v in attempts){'successor_execution_id':v['successor_execution_id'],'replacement_event_ids':v['replacement_event_ids'],'verified':v['valid'],if(v['valid']!=true)'problems':v['problems']}]});
          }
          for(final s in runs){
            final valid=[for(final v in verdicts)if(v['valid']==true&&v['successor_execution_id']==s.id){'original_event_id':v['original_event_id'],'replacement_event_ids':v['replacement_event_ids'],'facts':v['facts']}];
            if(valid.isNotEmpty)successorRecords.add({'id':runs.length==1?rid:'$rid:${s.id}','kind':'verification_successor_evidence','successor_execution_id':s.id,'bindings':valid});
          }
        }
        final facts=await service.completionFacts(e,recordTesting:false,successorCandidates:successorRecords);
        final preview=store.previewEvidenceReconciliation(e,facts,(claim['generation'] as int?)??0,verificationSuccessor:successor,successorBindings:[for(final v in verdicts){'original_event_id':v['original_event_id'],'successor_execution_id':?v['successor_execution_id'],'replacement_event_ids':v['replacement_event_ids'],'verified':v['valid'],if(v['valid']!=true)'problems':v['problems'],if(v['valid']==true)'facts':v['facts'],'attempts':?v['attempts']}]);
        final remaining=((facts['verification'] as Map?)?['blockers'] as List?)??const [];
        if(args['apply']!=true)return _out('Evidence reconciliation preview',{...preview,if(successor!=null)...{'verification_successor_detected':detected,'verification_runs':[for(final r in runs)r.id],'remaining_blockers':remaining,'closure':remaining.isEmpty?'all open evidence items are verified':'${remaining.length} evidence item(s) remain open'}},{});
        if(args['preview_identity']!=preview['preview_identity']||id==null)throw StateError('The exact preview changed or its audit identity is missing; preview again.');
        if(successor!=null&&successorRecords.isEmpty&&((facts['verification'] as Map?)?['credited_checks_passed'] as int? ?? 0)<1)throw StateError('No binding to ${runs.map((r)=>r.id).join(' or ')} is verified: ${[for(final v in verdicts)'${v['original_event_id']}: ${(v['problems'] as List).join(' ')}'].join(' | ')} Nothing was recorded.');
        final disposition=args['record_rejected_experiment'];
        final result=claims.amendReviewed(e.id,expectedGeneration:preview['generation'] as int,amendmentId:id,write:(){
          // One audited step: if a requested disposition is refused, the audit entry is not left behind (a retry under the same
          // id would otherwise be answered 'already recorded' without the disposition).
          final snapshot=store.read(e);
          final addedBindings=<String>[];
          try{
          for(final r in successorRecords){if(appendSuccessorVerificationOnce(e,{...r,'at':DateTime.now().toUtc().toIso8601String(),'reason':reason.trim(),'caller':caller}).added)addedBindings.add('${r['id']}');}
          final applied=store.applyEvidenceReconciliation(e,preview,id:id,reason:reason,caller:caller);
          if(successorRecords.isNotEmpty)applied['remaining_blockers']=remaining;
          if(disposition is Map){
            // Same gates as the reviewer's own record_owner_report call; the review itself is untouched.
            final review=store.reviewOf(e);
            final hypothesis='${disposition['hypothesis_id'] ?? ''}'.trim().toLowerCase();
            if(hypothesis.isEmpty)throw StateError('hypothesis_id must identify the rejected approach.');
            final launched=e.continuation?['hypothesis_id'];
            if(launched!=null&&launched!=hypothesis)throw StateError("The rejected hypothesis must match the execution's durable proposal identity.");
            store.recordRejectedExperiment(e,{'outcome':'valid_rejected_experiment','review_at':review['at'],'hypothesis_id':hypothesis,'candidate_disposition':disposition['candidate_disposition'],'reason':reason.trim(),'at':DateTime.now().toUtc().toIso8601String(),'by':'Bridge evidence reconciliation ($id) for ${caller['oauth_client_id'] ?? caller['channel'] ?? 'authenticated caller'}; independent review unchanged'});
            applied['disposition']='valid_rejected_experiment';
          }
          return applied;
          }catch(_){if(snapshot!=null)store.restoreRecord(e,snapshot);for(final x in addedBindings){removeSuccessorVerification(e,x);}rethrow;}
        });
        if(disposition is Map)await reconciler?.reconcile(e.projectId,trigger:'evidence_reconciliation');
        return _out('Derived evidence reconciled; review unchanged.',result,{});
      }on StateError catch(error){throw ToolError(error.message);}on StaleReviewToken catch(error){throw ToolError(error.message);}
    }
    if(name=='amend_review_architecture_hold'){
      if(caller['authenticated']!=true||caller['oauth_client_id']!='local-cli'||args.containsKey('review_token'))throw ToolError('Use the authenticated local review-amendment CLI; consumed review tokens cannot amend a recorded decision.');
      final store=service.completions;if(store==null||autonomy?.decisions==null)throw ToolError('Review and owner-decision tracking must be available.');
      final at=arg<String>(args,'expected_review_at'),identity=arg<String>(args,'expected_review_identity'),id=arg<String>(args,'amendment_id'),reason=arg<String>(args,'reason');final generation=arg<int>(args,'expected_generation');
      if(at==null||identity==null||id==null||reason==null||generation==null)throw ToolError('Supply the exact review, evidence identity, generation, amendment id and reason.');
      final record=store.read(e)??const <String,Object?>{};
      final prior=(record['review_amendments'] as List? ?? const []).whereType<Map>().where((a)=>a['id']==id).firstOrNull;
      if(prior!=null){if(prior['review_at']!=at||prior['previous_evidence_identity']!=identity||prior['reason']!=reason.trim()||prior['previous_generation']!=generation||!reviewEvidenceMatches(e,record,identity))throw ToolError('This amendment id or review differs from the recorded amendment.');return _out('Review amendment already recorded.',{'execution_id':e.id,'amendment':prior,'unchanged':true},{'execution_id':e.id,'unchanged':true});}
      if(autonomy!.decisions!.open(e.projectId).any((d)=>d['execution_id']==e.id))throw ToolError('An actual owner decision is pending; it cannot be cleared by a metadata amendment.');
      try{
        final result=ReviewClaims(service.manager.config.stateDir).amendReviewed(e.id,expectedGeneration:generation,amendmentId:id,write:()=>store.amendDocumentationHold(e,expectedReviewAt:at,expectedIdentity:identity,amendmentId:id,reason:reason,expectedGeneration:generation,caller:caller));
        await reconciler?.reconcile(e.projectId,trigger:'review_metadata_amendment');
        return _out('Documentation review hold amended; original failed review and issues preserved.',{...result,'project_summary':summaries?.summary(e.projectId)},{});
      }on StateError catch(error){throw ToolError(error.message);}on StaleReviewToken catch(error){throw ToolError(error.message);}
    }
    if (name == 'record_owner_report') {
      final store = service.completions;
      if (store == null || store.read(e) == null) {
        throw ToolError('${e.id} has no completion record to report.');
      }
      final summary = arg<String>(args, 'summary')?.trim() ?? '';
      final reportStatus = arg<String>(args, 'report_status') ?? 'posted';
      if (reportStatus != 'posted' && reportStatus != 'failed') throw ToolError('report_status is posted or failed.');
      if (reportStatus == 'failed') {
        final reason = arg<String>(args, 'failure_reason')?.trim() ?? '';
        if (reason.length < 10) throw ToolError('"failure_reason" (why the report could not be posted) is required for report_status failed.');
        final failures = store.recordOwnerReportFailure(e, {
          'at': DateTime.now().toUtc().toIso8601String(),
          'by': 'ChatGPT (record_owner_report)',
          'reason': reason.length > 500 ? reason.substring(0, 500) : reason,
          'event_id': eventIdFor(e.id),
        });
        final posted = store.read(e)?['owner_report'] != null;
        return _out(
          'Report failure for ${e.id} recorded (${failures.length} failed attempt(s)). '
          '${posted ? 'An earlier report of this execution is still on record. ' : 'The owner report is still pending, not delivered. '}'
          'Nothing was reviewed, approved, launched or rerun; post the report when you can and record it with report_status posted.',
          {
            'report_state': posted ? 'posted' : 'failed',
            'failures': failures.length,
            'last_failure': failures.last,
            'execution_id': e.id,
          },
          {'execution_id': e.id, 'project': e.projectId, 'report_state': posted ? 'posted' : 'failed'},
        );
      }
      if (summary.length < 20) {
        throw ToolError('"summary" (the report you posted) is required.');
      }
      final engineering = arg<String>(args, 'engineering_outcome');
      if (engineering != null) {
        if (arg<String>(args, 'next_action') != null) throw ToolError('Record the experimental disposition separately from a terminal next_action, so a refused terminal outcome cannot partially change classification.');
        if (engineering != 'valid_rejected_experiment') {
          throw ToolError('engineering_outcome must be valid_rejected_experiment.');
        }
        final version = checkReviewVersion(supplied: arg<String>(args, 'expected_review_at'), review: store.reviewOf(e), claim: ReviewClaims(service.manager.config.stateDir).read(e.id));
        if (!version.ok) {
          throw ToolError('${version.problem} An experimental disposition binds only to the exact stored independent review version and never changes a running execution.');
        }
        final hypothesis = arg<String>(args, 'hypothesis_id')?.trim().toLowerCase() ?? '';
        if (hypothesis.isEmpty) throw ToolError('hypothesis_id must identify the rejected approach; future autonomous work must choose a different hypothesis.');
        final launchedHypothesis = e.continuation?['hypothesis_id'];
        if (launchedHypothesis != null && launchedHypothesis != hypothesis) {
          throw ToolError("The hypothesis must match the execution's durable proposal identity.");
        }
        try {
          store.recordRejectedExperiment(e, {'outcome':engineering,'review_at':arg<String>(args,'expected_review_at'),
            'hypothesis_id':hypothesis,'candidate_disposition':arg<String>(args,'candidate_disposition'),
            'reason':summary,'at':DateTime.now().toUtc().toIso8601String(),'by':'ChatGPT (record_owner_report)'});
        } on StateError catch (error) {
          throw ToolError(error.message);
        }
      }
      final outcome = arg<String>(args, 'next_action');
      if (outcome != null) {
        final review = store.reviewOf(e);
        final expected = arg<String>(args, 'expected_review_at');
        final reason = arg<String>(args, 'next_action_reason')?.trim() ?? '';
        if (!const ['goal_completed','blocked','stopped','experiment_closed'].contains(outcome)) {
          throw ToolError('next_action must be goal_completed, blocked, stopped or experiment_closed.');
        }
        if (reason.length < 20) throw ToolError('next_action_reason (at least 20 characters) is required for a post-review outcome.');
        final version = checkReviewVersion(supplied: expected, review: review, claim: ReviewClaims(service.manager.config.stateDir).read(e.id));
        if (!version.ok) throw ToolError('${version.problem}');
        final current = automation?.continuation.evaluate(e.projectId);
        // An experiment whose evidence linked verification runs verified closes after the final run's review, although
        // that run is now the latest work; every other outcome needs the reviewed execution itself to be the latest.
        final throughChain = current == null || current.predecessor.id == e.id ? null : store.verificationCloseoutProblem(e, current.predecessor);
        if ((current?.predecessor.id != e.id && (outcome != 'experiment_closed' || throughChain != null)) || service.manager.activeFor(e.projectId) != null) {
          final runs = verificationRuns(service.manager, e, store.reviewOf(e)['at']).runs;
          throw ToolError('The project moved on; read current state instead of closing an older review.'
              '${runs.isEmpty || current == null ? '' : outcome != 'experiment_closed' ? ' Only experiment_closed can close ${e.id} through its verification runs.' : ' $throughChain'}');
        }
        if (outcome == 'goal_completed' && (e.state != ExecutionState.completed || review['status'] != 'reviewed' || review['acceptance_met'] != true || autonomy?.evidenceConflict(e) != null || current?.planned != null || (current?.block != null && current?.block?.code != 'goal_completed'))) {
          throw ToolError('Goal completion needs an accepted successful execution without conflicting evidence or a pending successor plan.');
        }
        final decisionId = arg<String>(args, 'decision_id');
        // The explicit disposition names its dependency. An independent
        // preparation need not itself have a launch block for that decision.
        if (outcome == 'experiment_closed' && !validRejectedExperiment(e, store.read(e) ?? const {})) {
          final record = store.read(e) ?? const <String, Object?>{};
          throw ToolError('experiment_closed needs a valid completed rejected experiment: ${record['review_disposition'] == null ? 'no valid_rejected_experiment disposition is recorded for this review (record it first with record_owner_report engineering_outcome valid_rejected_experiment; an accepted milestone uses goal_completed)' : rejectedExperimentProblem(e, record) ?? 'the disposition no longer matches the review'}.');
        }
        if (outcome == 'blocked' && (decisionId == null || autonomy?.decisions?.open(e.projectId).any((d) => d['id'] == decisionId) != true)) {
          throw ToolError('blocked requires an actual open owner decision for this project.');
        }
        if (outcome == 'stopped' && automation?.stateOf(e.projectId) == 'enabled' && service.batches?.read(e.projectId)?.status != 'complete') {
          throw ToolError('stopped requires owner pause/stop or a completed owner-finite batch; it never creates a new stop condition.');
        }
        try {
          store.recordPostReview(e, {'outcome':outcome,'reason':reason,'review_at':expected,
            'effort_id':(autonomy?.read(e.projectId)['development_effort'] as Map?)?['id'],
            'decision_id': ?decisionId,'at':DateTime.now().toUtc().toIso8601String()});
        } on StateError catch (error) { throw ToolError(error.message); }
      }
      final r = store.recordOwnerReport(e, {
        'destination': 'mcp_event_work_chat',
        'recorded_at': DateTime.now().toUtc().toIso8601String(),
        'by': 'ChatGPT (record_owner_report)',
        'summary': summary.length > 2000 ? summary.substring(0, 2000) : summary,
        'decision_id': ?arg<String>(args, 'decision_id'),
        'successor_execution_id': ?arg<String>(args, 'successor_execution_id'),
        'event_id': eventIdFor(e.id),
      });
      // The run has finished: continue what it left authorized and
      // planned, then report the state as observed now.
      await reconciler?.reconcile(e.projectId, trigger: 'owner_report');
      final now = summaries?.summary(e.projectId);
      // The successor of the reported execution itself (the summary's is
      // that of the project's latest one).
      final successor = service.manager
          .recent(e.projectId, limit: 200)
          .where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))
          .firstOrNull;
      final observed = now == null
          ? null
          : {
              'at': now['generated_at'],
              'headline': now['headline'],
              'active_execution': (now['execution'] as Map)['active'] == null
                  ? null
                  : ((now['execution'] as Map)['active'] as Map)['id'],
              'successor': successor?.id,
              'continuation_state':
                  (now['automation'] as Map)['continuation_state'],
              'pending_owner_decisions':
                  (now['owner_decisions'] as Map)['pending'],
            };
      if (observed != null) store.noteObservedState(e, observed);
      final reported = arg<String>(args, 'successor_execution_id');
      final corrections = [
        if (observed != null && observed['successor'] != reported)
          observed['successor'] == null
              ? 'Your report names successor $reported, but ${e.id} has none.'
              : 'Successor ${observed['successor']} is '
                    '${observed['active_execution'] == observed['successor'] ? 'running' : 'recorded'}'
                    '${reported == null ? '; your report did not name it' : ', not $reported'}.',
      ];
      return _out(
        'Owner report for ${e.id} recorded (${(r['repeats'] as int? ?? 0) > 0 ? 'already recorded; unchanged' : 'first record'}). '
        'It records your post in the Work chat; the Bridge cannot confirm the '
        'owner saw it.'
        '${corrections.isEmpty ? '' : ' The current state differs: ${corrections.join(' ')} Post project_summary.owner_report as a short correction.'}',
        {
          ...r,
          'observed_state': ?observed,
          'corrections': corrections,
          'project_summary': ?now,
          'post_review': automation?.postReviewStatus(e.projectId),
          'engineering_outcome': engineeringOutcome(e, store.read(e)!),
          'review_disposition': store.read(e)!['review_disposition'],
        },
        {
          'execution_id': e.id,
          'project': e.projectId,
          'repeats': r['repeats'],
          'corrections': corrections.length,
        },
      );
    }
    final Map<String, Object?> d;
    switch (name) {
      case 'get_execution_summary':
        final cont = handoff?.continuation.evaluate(e.projectId);
        final successor = service.manager
            .recent(e.projectId, limit: 50)
            .where((x) => x.followsExecutionId == e.id && occupiesSuccessorSlot(x))
            .firstOrNull;
        d = await service.summary(e)
          ..['review_amendment_context'] = {'expected_review_at':service.completions?.reviewOf(e)['at'],'expected_review_identity':service.completions?.read(e)==null?null:Execution.reviewEvidenceIdentity(service.completions!.read(e)!),'expected_generation':ReviewClaims(service.manager.config.stateDir).read(e.id)['generation']}
          ..['awaiting_review'] =
              service.completions?.awaitingReview(e.projectId) ?? const []
          // What may follow this execution: the shared decision for the
          // latest one; an older one was continued or superseded.
          // How the outcome reached the owner (kept apart from the review).
          ..['notification'] = deliveryFor(service.monitor, e)?['notification']
          ..['continuation'] = cont?.predecessor.id == e.id
              ? cont!.toJson()
              : isActive(e.state)
              ? null
              : {
                  'predecessor': e.id,
                  'state': successor == null ? 'superseded' : 'launched',
                  'successor': successor?.id,
                  'authorized': false,
                };
      case 'get_execution_events':
        final eventId = arg<String>(args, 'event_id');
        d = eventId != null
            ? service.event(
                e,
                eventId,
                offset: arg<int>(args, 'output_offset') ?? 0,
              )
            : service.events(
                e,
                afterSeq: arg<int>(args, 'after_seq'),
                types: (arg<List<Object?>>(args, 'types'))?.cast<String>(),
                minSeverity: arg<String>(args, 'min_severity'),
                since: _time(arg<String>(args, 'since'), 'since'),
                until: _time(arg<String>(args, 'until'), 'until'),
                limit: arg<int>(args, 'limit') ?? 50,
                latest: arg<bool>(args, 'latest') ?? false,
                includeOutput: arg<bool>(args, 'include_output') ?? true,
              );
      case 'get_code_changes':
        final view = arg<String>(args, 'view') ?? 'files';
        final path = arg<String>(args, 'path');
        final paths = [
          ...?(arg<List<Object?>>(args, 'paths'))?.cast<String>(),
          ?path,
        ];
        switch (view) {
          case 'files':
            d = await service.changeList(
              e,
              prefixes: (arg<List<Object?>>(args, 'prefixes'))?.cast<String>(),
              change: arg<String>(args, 'change'),
            );
          case 'diff':
            if (paths.isEmpty) {
              final listed = await service.changeList(
                e,
                prefixes: (arg<List<Object?>>(
                  args,
                  'prefixes',
                ))?.cast<String>(),
                change: arg<String>(args, 'change'),
              );
              paths.addAll([
                for (final f in (listed['files'] as List).cast<Map>())
                  '${f['path']}',
              ]);
              if (paths.isEmpty) throw ToolError('No changed files match.');
            }
            d = await service.diff(
              e,
              paths,
              offset: arg<int>(args, 'offset') ?? 0,
            );
          case 'content':
            if (path == null) throw ToolError('view="content" needs "path".');
            d = await service.changedFileContent(
              e,
              path,
              version: arg<String>(args, 'version') ?? 'after',
              startLine: arg<int>(args, 'start_line'),
              endLine: arg<int>(args, 'end_line'),
              symbol: arg<String>(args, 'symbol'),
            );
          default:
            throw ToolError('"view" must be files, diff or content.');
        }
      case 'get_test_evidence':
        d = await service.testEvidence(
          e,
          kind: arg<String>(args, 'kind'),
          status: arg<String>(args, 'status'),
          eventId: arg<String>(args, 'event_id'),
        );
      case 'get_error_report':
        d = await service.errorReport(
          e,
          classification: arg<String>(args, 'classification'),
          category: arg<String>(args, 'category'),
        );
      case 'get_review_evidence':
        d = await service.reviewEvidence(e);
      case 'set_review_status':
        final store = service.completions;
        if (store == null) throw ToolError('Review tracking is not enabled.');
        final status = arg<String>(args, 'status');
        if (status == null || !reviewStatuses.contains(status)) {
          throw ToolError(
            '"status" must be one of ${reviewStatuses.join(', ')}.',
          );
        }
        if (isActive(e.state)) {
          throw ToolError(
            'Execution ${e.id} is still ${e.lifecycle}; review it after it finishes.',
          );
        }
        if (isAbandonedLaunch(e)) {
          throw ToolError(
            'Execution ${e.id} has no finalized evidence (it was abandoned before '
            'starting a process, ${e.lifecycle}) and cannot be reviewed as complete. '
            'It has no review obligations.',
          );
        }
        if (service.manager.readEvidence(e) == null) {
          throw ToolError(
            'Execution ${e.id} has no finalized evidence, so it cannot be '
            'reviewed as complete. Check get_error_report for why.',
          );
        }
        await store.record(e);
        final token = arg<num>(args, 'review_token')?.toInt();
        // A repeated delivery of the same decision (another event-triggered
        // run, a retried call) is not a second review: the first stands.
        final prior = store.reviewOf(e);
        final claimState = ReviewClaims(
          service.manager.config.stateDir,
        ).read(e.id)['state'];
        bool same(String key) => prior[key] == arg<bool>(args, key);
        if (token == null &&
            claimState == 'reviewed' &&
            prior['status'] == status &&
            same('acceptance_met') &&
            same('architecture_concerns') &&
            same('user_decision_required')) {
          return _out(
            'Review status of ${e.id} was already $status (recorded '
            '${prior['at']}). Nothing was changed.',
            {'execution_id': e.id, 'review': prior, 'unchanged': true},
            {
              'execution_id': e.id,
              'project': e.projectId,
              'status': status,
              'unchanged': true,
            },
          );
        }
        final Map<String, Object?> r;
        try {
          // Fenced by the claim generation; the claim becomes "reviewed".
          r = ReviewClaims(service.manager.config.stateDir).decide(
            e.id,
            token: token,
            status: status,
            write: () => store.setReview(
              e,
              status: status,
              note: arg<String>(args, 'note'),
              acceptanceMet: arg<bool>(args, 'acceptance_met'),
              architectureConcerns: arg<bool>(args, 'architecture_concerns'),
              userDecisionRequired: arg<bool>(args, 'user_decision_required'),
              decisionKind: arg<String>(args, 'decision_kind'),
              decisionOperation: arg<String>(args, 'decision_operation'),
              decisionSummary: args['decision_summary'],
              decisionBlocks: [
                for (final b in (args['decision_blocks'] as List?) ?? const [])
                  if (protectedCategories.containsKey('$b')) '$b',
              ],
              openIssues: (args['open_issues'] as List?)
                  ?.map((x) => '$x'.trim())
                  .where((x) => x.isNotEmpty)
                  .toList(),
            ),
          );
        } on StateError catch (err) {
          throw ToolError(err.message);
        } on ArgumentError catch (err) {
          throw ToolError('${err.message}');
        } on StaleReviewToken catch (err) {
          throw ToolError(err.message);
        }
        if (status != 'not_reviewed') {
          onReviewed?.call(e);
          unawaited(reconciler?.reconcile(e.projectId, trigger: 'review'));
        }
        // A required owner decision exists durably at once, with its stable
        // id, so the approval request owed to the owner can name it (the
        // sync is idempotent).
        final raised = autonomy?.decisions
            ?.forExecution(e)
            .where((d) => d['review_at'] == (r['review'] as Map?)?['at'])
            .lastOrNull;
        return _out(
          'Review status of ${e.id} is now $status. The project was not changed.'
          '${raised == null ? '' : ' Owner decision ${raised['id']} is ${raised['state']}: report it to the owner as owner_notification describes (it is resolved only by the owner, in the Approval Center or with submit_owner_decision); unrelated work continues.'}',
          {
            'execution_id': e.id,
            'review': r['review'],
            'decision_id': ?raised?['id'],
            if (raised != null &&
                unresolvedDecisionStates.contains(raised['state']))
              'owner_notification': _ownerNotice(raised),
          },
          {'execution_id': e.id, 'project': e.projectId, 'status': status},
        );
      default:
        throw ToolError('Unknown tool "$name".');
    }
    service.completions?.noteReviewRequest(e, name);
    return _out('${_titles[name]} — ${e.id} (${e.lifecycle})', d, {
      'execution_id': e.id,
      'project': e.projectId,
      'state': e.lifecycle,
    });
  }

  Future<ToolOutput> _completionEvent(
    Map<String, Object?> args,
    Execution Function(Map<String, Object?> args) execution,
    T? Function<T>(Map<String, Object?> args, String key) arg,
  ) async {
    final eventId = arg<String>(args, 'event_id');
    Execution e;
    if (eventId != null) {
      final ev = events?.read(eventId);
      final execId =
          ev?['execution_id'] as String? ??
          (eventId.startsWith('evt-exec_') ? eventId.substring(4) : null);
      final found = execId == null ? null : service.manager.get(execId);
      if (found == null) {
        throw ToolError('Unknown completion event "$eventId".');
      }
      e = found;
      final named = args['project'];
      if (named != null && named != e.projectId) {
        throw ToolError(
          'Completion event "$eventId" belongs to project '
          '"${e.projectId}", not "$named". No decision was recorded.',
        );
      }
    } else {
      e = execution(args);
    }
    if (isActive(e.state)) {
      throw ToolError(
        '${e.id} is still ${e.lifecycle}; its completion event does not exist yet.',
      );
    }
    final id = eventId ?? eventIdFor(e.id);
    final before = events?.read(id);
    final s = await service.summary(e);
    final verified = (s['bridge_verified'] as Map?) ?? const {};
    final f = await service.facts(e);
    final files = await service.monitor.files.changes(e);
    final record = service.completions?.read(e) ?? const <String, Object?>{};
    final state = automation?.stateOf(e.projectId) ?? 'enabled';
    final reasons = ReviewService.humanIntervention(e, record, state);
    final ack = await events?.acknowledge(id, 'get_completion_event');
    // Reading the event never takes the review: a conversation reviewing
    // it reads it too. The GitHub-triggered task is told how to claim it
    // explicitly (get_pending_handoff with source "github_event").
    final next = handoff == null
        ? null
        : await handoff!.pending(
            e.projectId,
            source: 'github_event',
            claim: false,
          );
    final successor = service.manager.recent(e.projectId, limit: 50).where((x)=>x.followsExecutionId==e.id).firstOrNull;
    final proposal = automation?.read(e.projectId)['planned'] as Map?;
    final d = {
      'review': record['review'],
      'review_disposition': record['review_disposition'],
      'proposed_assignment': proposal?['follows_execution_id']==e.id ? proposal : null,
      'observed_launch': {'execution_id':successor?.id,'state':successor?.lifecycle ?? 'none','started_at':successor?.startedAt?.toIso8601String(),'held_reason':successor?.heldReason},
      'reporting': {'supported_event':'execution.completed','stopping_point_events':['owner.decision_required','work.blocked','work.failed','automation.stopped','work.ended'],'state_change_event':false,'platform_push_delivery':'unknown','owner_report':record['owner_report'],'note':'Event receipt, review, a recorded report and owner notification are separate facts. Re-read current state before reporting; queued is not running.'},
      'event': {
        'event_id': id,
        'delivery_state': ack == null
            ? 'not queued'
            : (ack['state'] == 'failed' ? 'failed' : 'acknowledged'),
        'channel': before?['channel'],
        'published': before?['published'],
        'duplicate': before?['acknowledged_at'] != null,
        'first_acknowledged_at': before?['acknowledged_at'],
        'test': before?['test'] == true,
      },
      'execution': {
        'id': e.id,
        'project': e.projectId,
        'state': e.lifecycle,
        'exit_code': e.exitCode,
        'finished_at': e.finishedAt?.toIso8601String(),
        'evidence_finalized': verified['finalized'],
        'authentication': verified['authentication'],
      },
      'changed_files': [
        for (final x
            in ((files['files'] as List?) ?? const []).cast<Map>().take(200))
          {
            'path': x['path'],
            'change': x['change'],
            'added': x['added'],
            'deleted': x['deleted'],
          },
      ],
      'tests_executed': [
        for (final c in f.checks.take(60))
          {
            'event_id': 'ev_${c['seq']}',
            'kind': c['kind'],
            'command': '${c['command']}'.length > 200
                ? '${'${c['command']}'.substring(0, 200)}…'
                : c['command'],
            'status': c['status'],
            'basis': c['basis'],
            'exit_code': c['exit_code'],
            'passed': ?c['passed'],
            'failed': ?c['failed'],
            'skipped': ?c['skipped'],
          },
      ],
      'change_aware_testing': record['change_aware_testing'],
      'errors': {
        'counts': f.errors.counts(),
        'open': [
          for (final x
              in f.errors.items
                  .where(
                    (x) =>
                        x.classification == 'active_unresolved' ||
                        x.classification == 'unverified',
                  )
                  .take(30))
            x.toJson(brief: true),
        ],
      },
      'permission_denials': [
        for (final x in f.errors.items.where(
          (x) => x.category == 'permission_denial',
        ))
          {
            'target': x.evidence['target'],
            'denial_kind': x.evidence['denial_kind'],
            'needs_user': x.evidence['needs_user'],
          },
      ],
      'status_md': (verified['status_md'] as Map?) ?? const {},
      'human_intervention': {
        'required': reasons.isNotEmpty,
        'reasons': reasons,
      },
      'claude_claims': s['claude_claims'],
      'next': next == null
          ? null
          : {
              'action': next['action'],
              'instructions': next['instructions'],
              'review_token':
                  (next['review_coordination'] as Map?)?['review_token'],
              'automation': next['automation'],
              'next_execution_id':
                  (next['latest_finished'] as Map?)?['next_execution_id'],
              'continuation': next['continuation'],
            },
      'rule':
          'Act on bridge-verified evidence, not on claims. event.duplicate '
          'means only that the event was fetched before; it never decides '
          'a review or a successor. When next_execution_id is set, the '
          'successor already exists: start nothing. Otherwise follow '
          'next.action: start a successor only for start_next_cycle or '
          'start_correction_cycle, with follows_execution_id, which refuses '
          'a second one.',
    };
    return _out('Completion event — ${e.id} (${e.lifecycle})', d, {
      'execution_id': e.id,
      'project': e.projectId,
      'event_id': id,
      'duplicate': before?['acknowledged_at'] != null,
    });
  }

  static const _titles = {
    'get_execution_summary': 'Execution summary',
    'get_execution_events': 'Execution events',
    'get_code_changes': 'Code changes',
    'get_test_evidence': 'Test evidence',
    'get_error_report': 'Error report',
    'get_review_evidence': 'Review evidence',
  };

  static DateTime? _time(String? v, String key) {
    if (v == null) return null;
    final t = DateTime.tryParse(v);
    if (t == null) throw ToolError('"$key" must be an ISO-8601 time.');
    return t.toUtc();
  }

  static ToolOutput _out(
    String title,
    Map<String, Object?> data,
    Map<String, Object?> structured,
  ) => ToolOutput.report(title, data, structured);
}

