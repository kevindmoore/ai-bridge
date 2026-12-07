import 'monitor_metrics.dart'
    show failureResolvedBy, negativeControlFor, testIdentityProven;

/// One reading of an execution's test and check evidence, shared by the Monitor and the connector so both
/// say the same thing. Every recorded failure lands in exactly one class and the raw events are never changed:
///
/// * `current_failures` - failed (or command_error) with no later verified pass covering it, and no verified
///   baseline. These are the genuine open failures.
/// * `baseline_failures` - failed, and bound by an audited explanation to a retained baseline report (every failing
///   test and error text equal, written before the execution). A name list alone never qualifies.
/// * `corrected_failures` - failed, then covered by a later verified pass of the same family and scope. The link
///   (`resolved_by`) names that pass. A later pass that does not cover the failure resolves nothing.
/// * `unknown_checks` - the Bridge could not judge the command (a wrapper that exited 0, a clipped or compound
///   command). Never counted as passed, never hidden.
///
/// The independent review is reported beside them, and a disagreement between the two is explained in plain
/// language with the next action. Nothing here accepts, rejects or alters a review or an evidence event.
Map<String, Object?> reconcileEvidence(
  List<Map<String, Object?>> checks, {
  Map? review,
  // The current error items (`ErrorItem.toJson`): tool, authentication and application errors are not checks, so the check
  // classification alone would drop them. Items backed by a check (same event) are already counted there and never twice.
  List<Map<String, Object?>> errors = const [],
}) {
  final current = <Map<String, Object?>>[];
  final baseline = <Map<String, Object?>>[];
  final corrected = <Map<String, Object?>>[];
  final unknown = <Map<String, Object?>>[];
  var passed = 0;
  // A step the Bridge derived from one command's retained outputs belongs to that command's own record. When the command
  // itself is already failed or unknown it is counted once, there, not again per step.
  final openCommands = {
    for (final c in checks)
      if (c['derived_from'] == null &&
          const ['failed', 'command_error', 'unknown'].contains(c['status']))
        c['seq'],
  };
  final stepCounts = <Object?, Map<String, int>>{};
  for (final c in checks) {
    if (c['derived_from'] == null) continue;
    final counts = stepCounts[c['seq']] ??= {};
    counts['${c['status']}'] = (counts['${c['status']}'] ?? 0) + 1;
  }
  for (var i = 0; i < checks.length; i++) {
    final c = checks[i];
    if (c['derived_from'] != null && openCommands.contains(c['seq'])) continue;
    final status = c['status'];
    if (status == 'passed') {
      passed++;
      continue;
    }
    final failing = status == 'failed' || status == 'command_error';
    if (!failing && status != 'unknown') continue;
    // Later means later in the transcript: derived steps are appended to the list, so order by sequence, never by position.
    final later = checks
        .where((x) => ((x['seq'] as int?) ?? 0) > ((c['seq'] as int?) ?? 0))
        .toList();
    final resolution = c['resolution'] as Map?;
    final computed = resolution == null && failing
        ? failureResolvedBy(c, later)
        : null;
    final negative = resolution == null && computed == null && failing
        ? negativeControlFor(c, later)
        : null;
    final entry = _entry(c, stepCounts[c['seq']]);
    if (resolution != null) {
      final kind = '${resolution['classification']}';
      if (kind == 'known_baseline') {
        if (failing) {
          baseline.add({
            ...entry,
            // An unchanged guard baseline the Bridge recognized itself names its baseline execution (2026-11-25).
            'provenance': resolution['automatic'] == true ? 'automatic_unchanged_baseline' : 'audited_explanation',
            'explanation_id': resolution['explanation_id'],
            'baseline_execution': ?resolution['baseline_execution'],
            'basis': _clip('${resolution['basis']}'),
          });
        }
      } else if (failing || resolution['successor_execution_id'] != null) {
        // An unknown check closed by a linked verification successor is shown as closed, naming the successor's check.
        corrected.add({
          ...entry,
          'resolved_by': '${resolution['event_id']}',
          'basis': _clip('${resolution['basis']}'),
        });
      }
      continue;
    }
    if (computed != null || negative != null) {
      final by = computed ?? negative!;
      corrected.add({
        ...entry,
        'resolved_by': 'ev_${by['seq']}',
        'basis': negative != null
            ? 'A later confirmed negative control accounts for this failure.'
            : 'A later verified passing check covers the same family and scope.',
      });
      continue;
    }
    if (failing) {
      final names = ((c['artifact'] as Map?)?['baseline'] as Map?);
      // A configured name list that matches the failing names is an UNVERIFIED claim: names alone prove nothing about why a test
      // fails, so it never clears the failure and never counts as a baseline failure. It is shown beside the failure.
      final nameClaim =
          names != null &&
          names['verified'] == true &&
          (names['new_failures'] as List?)?.isEmpty == true;
      current.add({
        ...entry,
        'basis': _clip(
          '${c['basis'] ?? 'No later check covers this failure.'}',
        ),
        'next_action': c['kind'] == 'test'
            ? 'Re-run it so a later passing run covers it, or, if it also fails on the unchanged baseline, record an evidence explanation (baseline_report_unchanged) naming the retained baseline report(s); matching names alone are not evidence: every failing test and error text must match.'
            : 'Re-run it so a later passing check of the same kind and scope covers it.',
        if (!testIdentityProven(c))
          'missing_identity':
              'Its package and file identity is not proven (no start directory or runner root was recorded), so no later pass can clear it: names alone are not identity. Re-run it so a pass with a recorded directory covers it.',
        if (nameClaim)
          'unverified_baseline_claim':
              'Every failing test is listed in the configured baseline file ${names['file']}. That is a claim, not evidence: names alone do not verify a baseline, so this failure stays current.'
        else if (names != null && names['configured'] != true)
          'note':
              'No baseline is configured for this project, so whether these failures are inherited is unverified.',
      });
    } else {
      unknown.add({
        ...entry,
        'basis': _clip(
          '${c['basis'] ?? 'No trustworthy verdict was retained.'}',
        ),
      });
    }
  }
  final checkEvents = {for (final c in checks) 'ev_${c['seq']}'};
  final others = <Map<String, Object?>>[
    for (final x in errors)
      if (const [
            'active_unresolved',
            'unverified',
          ].contains(x['classification']) &&
          !checkEvents.contains('${x['event_id']}'))
        {
          'event_id': x['event_id'],
          'category': x['category'],
          'classification': x['classification'],
          'title': _clip('${x['title']}', 200),
        },
  ];
  // Failed commands (not checks) that a linked verification successor re-ran and the Bridge verified.
  for (final x in errors) {
    final r = x['resolution'] as Map?;
    if (x['classification'] != 'corrected_and_verified' || r?['successor_execution_id'] == null || checkEvents.contains('${x['event_id']}')) continue;
    corrected.add({
      'event_id': x['event_id'],
      'kind': x['category'],
      'command': _clip('${x['title']}', 160),
      'resolved_by': '${r!['event_id']}',
      'basis': _clip('${r['basis']}'),
    });
  }
  final reviewBlock = _review(review);
  final counts = {
    'current_failures': current.length,
    'baseline_failures': baseline.length,
    'corrected_failures': corrected.length,
    'unknown_checks': unknown.length,
    'other_errors': others.length,
    'passed_checks': passed,
  };
  final disagreement = _disagreement(reviewBlock, counts);
  return {
    'counts': counts,
    'current_failures': current,
    'baseline_failures': baseline,
    'corrected_failures': corrected,
    'unknown_checks': unknown,
    'other_errors': others,
    'review': reviewBlock,
    'agreement': disagreement == null ? 'consistent' : 'disagrees',
    'disagreement': ?disagreement,
    'headline': headline(counts, reviewBlock),
    'how_to_read':
        'Raw events are never rewritten. A failure is corrected only by a later verified pass that covers it; a baseline failure needs retained baseline evidence (matching names alone do not count); unknown checks are not passes.',
  };
}

/// The one-line summary both surfaces show.
String headline(Map counts, Map review) {
  String n(String k, String label) => '${counts[k]} $label';
  final parts = [
    n('current_failures', 'current failure(s)'),
    n('baseline_failures', 'verified baseline failure(s)'),
    n('corrected_failures', 'corrected'),
    n('unknown_checks', 'unknown'),
    if ((counts['other_errors'] as int? ?? 0) > 0)
      n('other_errors', 'other unresolved error(s)'),
  ].join(' · ');
  return '$parts · independent review: ${review['label']}';
}

Map<String, Object?> _entry(Map<String, Object?> c, Map<String, int>? steps) =>
    {
      'steps': ?steps,
      'event_id': 'ev_${c['seq']}',
      if (c['step'] != null) 'step': c['step'],
      'kind': c['kind'],
      'command': _clip('${c['command'] ?? ''}', 160),
    };

Map<String, Object?> _review(Map? review) {
  final status = review?['status'];
  final met = review?['acceptance_met'];
  if (review == null || status == null || status == 'not_reviewed') {
    return {'state': 'awaiting', 'label': 'not recorded yet'};
  }
  if (status == 'needs_correction' || met == false) {
    return {
      'state': 'not_met',
      'label': 'acceptance NOT met',
      'at': review['at'],
    };
  }
  if (met == true) {
    return {'state': 'accepted', 'label': 'accepted', 'at': review['at']};
  }
  return {
    'state': 'reviewed',
    'label': 'reviewed (acceptance not stated)',
    'at': review['at'],
  };
}

Map<String, Object?>? _disagreement(Map review, Map counts) {
  final open =
      (counts['current_failures'] as int) +
      (counts['unknown_checks'] as int) +
      (counts['other_errors'] as int? ?? 0);
  final state = review['state'];
  if (state == 'accepted' && open > 0) {
    final parts = [
      if ((counts['current_failures'] as int) > 0)
        '${counts['current_failures']} failed check(s) that no later verified pass or retained baseline covers',
      if ((counts['unknown_checks'] as int) > 0)
        '${counts['unknown_checks']} check(s) the Bridge could not judge',
      if ((counts['other_errors'] as int? ?? 0) > 0)
        '${counts['other_errors']} unresolved error(s) that are not checks (tool, authentication or application errors)',
    ].join(' and ');
    return {
      'summary':
          'The independent review accepted this work, but the Bridge evidence still shows $parts. The review does not verify those checks, and the Bridge has not changed the review or any recorded event.',
      'next_action':
          'Look at the listed checks. Re-run a failed check so a later passing run covers it, or, if it also fails on the unchanged baseline, record an evidence explanation that points at the retained baseline report. Unknown checks need a re-run in a form whose result can be verified. Then the evidence will agree with the review.',
    };
  }
  if ((state == 'not_met') && open == 0) {
    return {
      'summary':
          'The independent review says acceptance was NOT met, although the Bridge evidence shows no open failures or unknown checks. The evidence does not contradict the review: it may rest on a requirement the tests do not cover.',
      'next_action':
          'Read the review\'s reason and address it; passing checks do not replace it.',
    };
  }
  if (state == 'awaiting' && open > 0) {
    return {
      'summary':
          'No independent review is recorded yet, and the Bridge evidence has open items.',
      'next_action':
          'Resolve or explain the listed checks, then record the review.',
    };
  }
  return null;
}

String _clip(String s, [int n = 280]) =>
    s.length <= n ? s : '${s.substring(0, n)}…';

/// The label every surface puts on counts read from an immutable completion snapshot: they describe what was counted when the
/// completion was finalized, are never rewritten, and are history rather than the current verdict (that is
/// `evidence_reconciliation`, recomputed from the recorded events and retained files each time).
const completionSnapshotBasis = {
  'basis': 'completion_snapshot',
  'note':
      'Counted when the completion was finalized and kept unchanged. This is history, not the current verdict; the current classification is evidence_reconciliation.',
};
