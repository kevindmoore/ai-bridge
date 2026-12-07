import '../execution/execution.dart';
import '../monitor/evidence_reconciliation.dart' show completionSnapshotBasis;
import 'completion.dart' show engineeringOutcome;
import 'event_timeline.dart' show pacificDisplay;

/// The separate facts of a finished execution's closure, so no single word has to stand for all of them.
///
/// A completed task, a recorded independent review, an unmet scientific criterion, a technical closure blocker and a saved
/// next proposal are different things. This reads them side by side from the durable records and never lets one imply
/// another: "review not accepted" is never used for a Bridge classification problem, a saved proposal is never a started
/// successor.
Map<String, Object?> completionLifecycle({
  required Execution latest,
  required Map<String, Object?> record,
  required Map? post,
  required Map? planned,
  required Execution? successor,
  Object? continuationReason,
  // The current evidence reading (`reconcileEvidence`); null when the caller did not compute it.
  Map<String, Object?>? currentEvidence,
}) {
  String at(Object? iso) {
    final t = iso is String ? DateTime.tryParse(iso) : null;
    return t == null ? 'unknown' : pacificDisplay(t.toUtc());
  }

  final review = record['review'] as Map? ?? const {};
  final reviewed =
      review['status'] == 'reviewed' || review['status'] == 'needs_correction';
  // One classification for every reader: the same function the summary and the continuation use.
  final outcome = engineeringOutcome(latest, record);
  final classified = outcome == 'valid_rejected_experiment';
  final closed = post?['state'] == 'experiment_closed';
  final blockedClosure = post?['state'] == 'awaiting_review_disposition';
  final diagnostic = post?['diagnostic'] as Map? ?? const {};
  final blockers = (diagnostic['blockers'] as List? ?? const [])
      .whereType<Map>()
      .toList();
  String candidate;
  if (classified) {
    candidate = 'Rejected: the experiment ran and its criteria were not met.';
  } else if (reviewed && review['acceptance_met'] == false) {
    candidate =
        'Not accepted by the independent review; the Bridge has not yet classified the result.';
  } else {
    candidate = reviewed
        ? 'Accepted by the independent review.'
        : 'Not yet reviewed.';
  }

  Map<String, Object?> closure;
  if (closed) {
    closure = {
      'state': 'resolved',
      'text': post?['execution_id'] != null && post?['execution_id'] != latest.id
          ? 'Closed: the rejected candidate of ${post!['execution_id']} is isolated and that experiment is closed after this verification run\'s review. The broader objective is unresolved.'
          : 'Closed: the rejected candidate is isolated and the experiment is closed. The broader objective is unresolved.',
      'execution_id': ?post?['execution_id'],
    };
  } else if (blockedClosure) {
    closure = {
      'state': 'blocked',
      'text': blockers.isEmpty
          ? 'Closure is blocked by the Bridge\'s classification, not by the review: ${post?['reason'] ?? continuationReason ?? 'reason unavailable'}'
          : 'Closure is blocked by the Bridge\'s evidence classification, not by the independent review: ${blockers.length} blocker(s).',
      'blockers': blockers,
    };
  } else if (classified) {
    closure = {
      'state': 'classified',
      'text':
          'Classified as a valid rejected experiment; closure is not yet recorded.',
    };
  } else {
    closure = {'state': 'not_applicable', 'text': 'No closure is pending.'};
  }

  Map<String, Object?> proposal;
  if (planned == null || planned['follows_execution_id'] != latest.id) {
    proposal = {
      'state': 'none',
      'text': 'No next proposal is saved for this execution.',
    };
  } else {
    final approval = planned['approval'] as Map? ?? const {};
    proposal = {
      'state': successor == null ? 'saved' : 'consumed',
      'id': planned['id'] ?? planned['proposal_id'],
      'hypothesis':
          (planned['continuation'] as Map?)?['hypothesis_id'] ??
          planned['hypothesis_id'],
      'objective': planned['objective'],
      'approval': approval['state'] ?? 'not_approved',
      'text':
          'Saved and unchanged. Saved is not approved and not started; whatever authority it needs is evaluated separately.',
    };
  }

  final successorState = successor == null
      ? 'absent'
      : successor.startedAt != null
      ? 'started'
      : 'queued';
  return {
    'claude_task': {
      'state': latest.state == ExecutionState.completed
          ? 'completed'
          : latest.state.name,
      'at': latest.finishedAt?.toUtc().toIso8601String(),
      'local': latest.finishedAt == null
          ? null
          : at(latest.finishedAt!.toUtc().toIso8601String()),
    },
    'independent_review': {
      'state': reviewed ? 'recorded' : 'not_recorded',
      'at': review['at'],
      'local': at(review['at']),
      'acceptance_met': review['acceptance_met'] == true,
      'text': reviewed
          ? 'Recorded${review['acceptance_met'] == true ? '' : '; acceptance criteria not met'}. The Bridge never rewrites it.'
          : 'No independent review is recorded.',
    },
    // Quality gates are their own fact: a failed gate stays failed whatever the disposition, and "inherited" means only that
    // an exact identity comparison found no new failure, never that the gate passed.
    'quality_gates': () {
      final v = record['verification'] as Map? ?? const {};
      final errors = record['errors'] as Map? ?? const {};
      // What was counted when the completion was finalized. Immutable history, labelled as such, never a current verdict.
      final snapshot = {
        ...completionSnapshotBasis,
        'failed_checks': (v['checks_failed'] as int? ?? 0) + (v['checks_command_error'] as int? ?? 0),
        'unresolved_failed_checks': v['unresolved_checks_failed'] as int? ?? 0,
        'inherited_failed_checks': v['inherited_checks_failed'] as int? ?? 0,
        'unresolved_unknown_checks': v['unresolved_checks_unknown'] as int? ?? 0,
        'inherited_error_reports': errors['known_baseline'] ?? 0,
      };
      final now = currentEvidence;
      if (now == null) {
        // The current reading was not computed for this view: say so, and show only the labelled snapshot.
        return {
          'state': 'current_evidence_not_computed',
          'basis': 'completion_snapshot',
          'text': 'The current evidence classification was not computed for this view; read get_test_evidence for it. The counts below are the completion snapshot (history).',
          'historical_snapshot': snapshot,
        };
      }
      final counts = (now['counts'] as Map).cast<String, int>();
      final current = counts['current_failures']!;
      final unknown = counts['unknown_checks']!;
      final baseline = counts['baseline_failures']!;
      final corrected = counts['corrected_failures']!;
      final others = counts['other_errors'] ?? 0;
      final state = current > 0 || unknown > 0 || others > 0
          ? 'failing'
          : baseline > 0
          ? 'failed_inherited'
          : 'passing';
      return {
        'state': state,
        'basis': 'current_evidence',
        'current_failures': current,
        'baseline_failures': baseline,
        'corrected_failures': corrected,
        'unknown_checks': unknown,
        // Unresolved tool, authentication and application errors are not checks; they keep the gate failing whatever the tests say.
        'other_unresolved_errors': others,
        // Same fields as before, now from the current reading.
        'unresolved_failed_checks': current,
        'inherited_failed_checks': baseline,
        'unresolved_unknown_checks': unknown,
        'review': now['review'],
        'agreement': now['agreement'],
        'disagreement': now['disagreement'],
        'historical_snapshot': snapshot,
        'text': switch (state) {
          'failing' => 'Quality gates are failing now: $current current failure(s), $unknown unverifiable check(s) and $others other unresolved error(s) (not checks); none of that is hidden by the review or a disposition. $corrected earlier failure(s) are corrected by covering evidence; the completion snapshot below is history.',
          'failed_inherited' => 'Quality gates stay FAILED. Every remaining failure is bound to retained baseline evidence by an audited explanation (inherited is not passed).',
          _ => 'No failed quality gate is open in the current evidence.',
        },
      };
    }(),
    'disposition': {
      'outcome': outcome,
      'text': switch (outcome) {
        'valid_rejected_experiment' => 'Valid rejected experiment: the experiment ran and was rejected. Acceptance stays false.',
        'milestone_achieved' => 'Accepted milestone.',
        'defective_work' => 'Defective work: a bounded correction is the next step.',
        _ => reviewed ? 'Unclassified: the independent reviewer must record a disposition or a correction.' : 'No review yet.',
      },
    },
    'candidate_result': candidate,
    'closure': closure,
    'next_proposal': proposal,
    'successor': {
      'state': successorState,
      'id': successor?.id,
      'queued_at': successor?.createdAt.toUtc().toIso8601String(),
      'started_at': successor?.startedAt?.toUtc().toIso8601String(),
      'text': successor == null
          ? 'No successor exists: planned is not started.'
          : 'Successor ${successor.id} is $successorState (observed from its own execution record).',
    },
    'summary': [
      'Claude task: ${latest.lifecycle}${latest.finishedAt == null ? '' : ' ${at(latest.finishedAt!.toUtc().toIso8601String())}'}.',
      'Independent review: ${reviewed ? 'recorded ${at(review['at'])}' : 'not recorded'}.',
      'Candidate result: $candidate',
      'Closure: ${closure['text']}',
      'Next proposal: ${proposal['text']}',
    ].join(' '),
  };
}
