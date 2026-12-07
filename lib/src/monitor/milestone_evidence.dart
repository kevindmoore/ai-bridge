import '../execution/execution.dart';
import '../review/bridge_constants.dart';
import 'evaluation_counter.dart';
import 'monitor_criteria.dart' show inheritedOnly;
import 'monitor_metrics.dart';

/// One evidence part's verdict.
typedef PartState = ({
  String state,
  String detail,
  String? at,
  bool verifiable,
  bool reopened,
  Map<String, Object?>? counter,
});

/// Everything the evidence rules read, gathered once per summary.
class EvidenceContext {
  EvidenceContext({
    required this.e,
    required this.m,
    required this.checks,
    required this.evidence,
    required this.review,
    required this.decisionBlocker,
    required this.statusFile,
    required this.projectRoot,
    required this.counter,
    this.processAlive = false,
  });

  final Execution e;
  final ExecutionMetrics m;
  final List<Map<String, Object?>> checks;
  final Map<String, Object?> evidence;
  final Map? review;
  final String? decisionBlocker;
  final String? statusFile;
  final String projectRoot;
  final EvaluationCounter counter;

  /// Claude Code's process is alive on this machine (a running execution).
  final bool processAlive;

  bool get ended => !isActive(e.state);

  /// Claude Code has exited and the Bridge is collecting its evidence.
  bool get finalizing => e.state == ExecutionState.finalizing;
}

PartState _s(
  String state,
  String detail, {
  String? at,
  bool verifiable = true,
  bool reopened = false,
  Map<String, Object?>? counter,
}) => (
  state: state,
  detail: detail,
  at: at,
  verifiable: verifiable,
  reopened: reopened,
  counter: counter,
);

/// One evidence part, judged by its kind (see `evidenceKinds`).
PartState judgePart(Map p, EvidenceContext cx) {
  final match = p['match'] as String?;
  return switch (p['kind']) {
    'edits' => _edits(match, cx),
    'check' => _check(match, p['type'] as String? ?? 'test', cx),
    'command' => _command(match!, p['progress'] as Map?, cx),
    'status_file' => _status(cx),
    'environment' => _environment(cx),
    'review' => _review(cx),
    _ => _unverifiable(cx),
  };
}

/// A step the Bridge has no check for: only the independent ChatGPT review
/// can confirm it, so it waits for that review (never an error, never
/// completed on Claude's word). An accepted review completes it.
PartState _unverifiable(EvidenceContext cx) {
  final r = cx.review;
  final decided = cx.ended && r != null && r['status'] != null;
  if (decided && r['status'] == 'reviewed' && r['acceptance_met'] == true) {
    return _s(
      'completed',
      'Accepted by the independent ChatGPT review (no Bridge check for '
          'this step)',
      at: r['at'] as String?,
      verifiable: false,
    );
  }
  if (decided && r['status'] != 'not_reviewed') {
    return _s(
      'not_accepted',
      'Not individually verified: this step has no Bridge check, and the '
          'independent review did not accept the assignment as a whole (it '
          'did not rate this step on its own; see the review\'s open issues)',
      verifiable: false,
    );
  }
  return _s(
    'review_pending',
    'No Bridge check for this step: confirmed by the independent ChatGPT '
        'review',
    verifiable: false,
  );
}

/// Where Claude Code ran, from the Bridge's own launch record (or, for a
/// run started before the Bridge recorded it, its live process here).
PartState _environment(EvidenceContext cx) {
  final h = cx.e.host;
  String where(Map<String, Object?> h) =>
      '${h['hostname']} (${h['arch']}, ${h['os']}) in ${h['workspace']} '
      'for project ${cx.e.projectId}';
  if (h != null) {
    return _s(
      'completed',
      'Ran on ${where(h)} (recorded by the Bridge at launch)',
      at: cx.e.startedAt?.toIso8601String(),
    );
  }
  if (!cx.ended && cx.processAlive) {
    final agentName = agentDisplayName(cx.e.agent);
    return _s(
      'completed',
      '$agentName (pid ${cx.e.pid}) is running on '
          '${where(Execution.currentHost(cx.projectRoot))}',
      at: cx.e.startedAt?.toIso8601String(),
    );
  }
  if (cx.e.startedAt == null) return _s('pending', 'Not started yet');
  // No record: like any step without a Bridge check, the review decides.
  final viaReview = _unverifiable(cx);
  return viaReview.state != 'review_pending'
      ? viaReview
      : _s(
          'review_pending',
          'The Bridge did not record this run\'s host (started before it '
              'did): confirmed by the independent ChatGPT review',
          verifiable: false,
        );
}

PartState _edits(String? match, EvidenceContext cx) {
  bool wanted(String f) =>
      (match == null || f.contains(match)) &&
      (cx.statusFile == null || !f.endsWith(cx.statusFile!));
  final snap = cx.evidence['git'] as Map?;
  if (snap != null && snap['available'] == true) {
    final files = [
      for (final c in (snap['changed_files'] as List? ?? const []))
        if (wanted('$c'.replaceFirst(RegExp(r'^\S+\s+'), ''))) c,
    ];
    return files.isNotEmpty
        ? _s(
            'completed',
            '${files.length} matching file(s) changed (bridge snapshot)',
            at: cx.e.finishedAt?.toIso8601String(),
          )
        : _s('failed', 'No matching change in the bridge snapshot');
  }
  final edited = cx.m.filesEditedByTools.where(wanted).length;
  if (cx.finalizing) {
    return _s(
      'awaiting_verification',
      '$edited file(s) edited; the Bridge is taking its final snapshot',
    );
  }
  if (cx.ended) {
    return _s(
      'unavailable',
      'Evidence unavailable: the run ended without a Bridge snapshot',
    );
  }
  return edited == 0
      ? _s('pending', 'No matching file edited yet')
      : _s(
          'in_progress',
          '$edited file(s) edited so far; confirmed by the final snapshot',
        );
}

/// Verified results of tests ([type] `test`), analyzer or format checks
/// (`validate`) or builds (`build`); [match] narrows to one command.
PartState _check(String? match, String type, EvidenceContext cx) {
  final what = switch (type) {
    'validate' => 'analyzer or format check',
    'build' => 'build',
    _ => 'test',
  };
  final runs = cx.checks
      .where(
        (c) => match == null
            ? c['kind'] == type
            : '${c['command']}'.contains(match),
      )
      .toList();
  if (runs.isEmpty) {
    // Reconciled at the end: never run in this execution is not done.
    return cx.ended
        ? _s('failed', 'Not done: no matching $what ran in this execution')
        : _s('pending', match == null ? 'No $what run yet' : 'Not run yet');
  }
  bool passed(Map c) =>
      c['status'] == 'passed' ||
      (c['status'] == 'failed' && inheritedOnly(c.cast()));
  final verified = runs
      .where((c) => c['status'] == 'passed' || c['status'] == 'failed')
      .toList();
  final running = runs.any((c) => c['status'] == 'running');
  if (verified.isEmpty) {
    return cx.ended
        ? _s(
            'unavailable',
            'Evidence unavailable: ${runs.length} run(s), none with a '
                'verified outcome',
          )
        : _s('in_progress', running ? 'Running' : 'Ran; outcome not verified');
  }
  final last = verified.last;
  final at = last['ts'] as String?;
  final counts = [
    if (last['passed'] != null) '${last['passed']} passed',
    if (last['failed'] != null) '${last['failed']} failed',
  ].join(', ');
  if (passed(last)) {
    return _s(
      'completed',
      'Latest verified run passed${counts.isEmpty ? '' : ' ($counts)'}'
          '${running ? '; re-running now' : ''}',
      at: at,
    );
  }
  final reopened = verified.sublist(0, verified.length - 1).any(passed);
  return _s(
    'failed',
    '${reopened ? 'Reopened: passed earlier, then a' : 'Latest'} verified run '
        'failed${counts.isEmpty ? '' : ' ($counts)'}'
        '${running ? '; re-running now' : ''}',
    reopened: reopened,
  );
}

PartState _command(String match, Map? progress, EvidenceContext cx) {
  final runs = cx.m.commandRuns.values
      .where((r) => '${r['command']}'.contains(match))
      .toList();
  final since = cx.e.startedAt ?? cx.e.createdAt;
  final counter = progress == null
      ? null
      : cx.counter.count(
          projectRoot: cx.projectRoot,
          spec: progress,
          since: since,
        );
  final running = runs.any((r) => r['status'] == 'running');
  final last = runs.lastOrNull;
  if (counter != null && counter['available'] == true) {
    final done = counter['completed'] as int;
    final total = counter['total'] as int;
    final text = '$done of $total completed (validated output)';
    if (done >= total) return _s('completed', text, counter: counter);
    if (running || !cx.ended) {
      return _s('in_progress', text, counter: counter);
    }
    return _s('failed', 'Stopped at $text', counter: counter);
  }
  if (runs.isEmpty) {
    return cx.ended
        ? _s(
            'failed',
            'Not done: the command did not run in this execution',
            counter: counter,
          )
        : _s('pending', 'Not run yet', counter: counter);
  }
  if (running) {
    return _s(
      'in_progress',
      counter == null ? 'Running' : 'Running; ${counter['reason']}',
      counter: counter,
    );
  }
  if (last!['exit_code'] != null && last['exit_code'] != 0) {
    return _s(
      'failed',
      'Last run exited ${last['exit_code']}',
      counter: counter,
    );
  }
  return _s(
    cx.ended ? 'review_pending' : 'in_progress',
    'Ran ${runs.length} time(s); an exit status alone does not verify the '
    'result${cx.ended ? ', so the independent review confirms it' : ''}'
    '${counter == null ? '' : ' (${counter['reason']})'}',
    verifiable: !cx.ended,
    counter: counter,
  );
}

PartState _status(EvidenceContext cx) {
  final file = cx.statusFile ?? 'the status file';
  final changed = (cx.evidence['status_file'] as Map?)?['changed'];
  if (changed == true) {
    return _s(
      'completed',
      '$file changed (bridge snapshot)',
      at: cx.e.finishedAt?.toIso8601String(),
    );
  }
  if (changed == false) {
    return _s('failed', '$file not changed (bridge snapshot)');
  }
  final edited =
      cx.statusFile != null &&
      cx.m.filesEditedByTools.any((f) => f.endsWith(cx.statusFile!));
  if (cx.finalizing) {
    return _s(
      'awaiting_verification',
      '$file ${edited ? 'edited' : 'not edited by a tool'}; the Bridge is '
          'taking its final snapshot',
    );
  }
  if (cx.ended) {
    return _s(
      'unavailable',
      'Evidence unavailable: the run ended without a Bridge snapshot',
    );
  }
  return edited
      ? _s('in_progress', '$file edited; confirmed by the final snapshot')
      : _s('pending', '$file not edited yet');
}

PartState _review(EvidenceContext cx) {
  final status = cx.review?['status'];
  final at = cx.review?['at'] as String?;
  if (cx.ended && cx.evidence.isNotEmpty) {
    if (status == 'needs_correction') {
      return _s('failed', 'ChatGPT recorded: needs correction');
    }
    if (status == 'reviewed') {
      if (cx.decisionBlocker != null) {
        return _s('blocked', cx.decisionBlocker!);
      }
      final met = cx.review?['acceptance_met'];
      return _s(
        'completed',
        met == true
            ? 'Reviewed; acceptance recorded as met'
            : met == false
            ? 'Reviewed; acceptance recorded as NOT met'
            : 'Reviewed',
        at: at,
      );
    }
    return _s(
      'review_pending',
      'Finished and finalized: awaiting the independent ChatGPT review',
    );
  }
  if (cx.ended) {
    return _s(
      'unavailable',
      'Evidence unavailable: the run ended without finalized Bridge evidence',
    );
  }
  return _s(
    'pending',
    cx.finalizing
        ? 'The Bridge is finalizing the evidence; the review follows'
        : 'After the run ends and the Bridge finalizes its evidence',
  );
}
