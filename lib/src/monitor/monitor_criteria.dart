import '../security/redact.dart';
import 'monitor_event_model.dart';

/// One acceptance criterion as registered with the assignment.
typedef Criterion = ({String id, String label, String text});

final _numbered = RegExp(r'(?:^|\s)\(?(\d{1,2})[.)]\s+');
final _bullet = RegExp(r'^\s*(?:[-*•]|\d{1,2}[.)])\s+(.*)$');

/// Splits the recorded acceptance criteria into items: an inline or
/// line-by-line numbered list ("1) … 2) …", "1. …"), else bullet lines,
/// else the whole text as one criterion. Numbers count as markers only
/// in sequence from 1, so "p50 <= 12.5 s" or "+3 -1" never split a
/// criterion. Returns an empty list when nothing was recorded.
List<Criterion> parseCriteria(String? text) {
  final t = (text ?? '').trim();
  if (t.isEmpty) return const [];
  final marks = <RegExpMatch>[];
  for (final m in _numbered.allMatches(t)) {
    if (int.parse(m[1]!) == marks.length + 1) marks.add(m);
  }
  if (marks.length >= 2) {
    return [
      for (var i = 0; i < marks.length; i++)
        (
          id: 'c${i + 1}',
          label: '${i + 1}',
          text: t
              .substring(
                marks[i].end,
                i + 1 < marks.length ? marks[i + 1].start : t.length,
              )
              .trim(),
        ),
    ];
  }
  final bullets = [
    for (final l in t.split('\n'))
      if (_bullet.firstMatch(l) case final m?) m[1]!.trim(),
  ];
  if (bullets.length >= 2) {
    return [
      for (var i = 0; i < bullets.length; i++)
        (id: 'c${i + 1}', label: '${i + 1}', text: bullets[i]),
    ];
  }
  return [(id: 'c1', label: '1', text: t)];
}

final _criteriaHeading = RegExp(r'acceptance|criteri', caseSensitive: false);
final _heading = RegExp(r'^\s*(?:#+\s|\*\*[^*]+\*\*\s*:?\s*$|[^\s].*:\s*$)');
final _listItem = RegExp(r'^\s*(?:[-*•>|]\s*)*(?:\*\*)?\(?\d{1,2}[.)]');

/// The line of Claude's final report that refers to criterion [label], or
/// null. An explicit reference ("Criterion 1", "AC1", "#1") counts
/// anywhere; a bare list number ("1)", "1.") only inside a section whose
/// heading mentions acceptance or criteria, so an unrelated numbered list
/// (next steps, findings) is never taken for a claim. Shown verbatim as
/// Claude's claim; never interpreted as a result.
String? claimFor(String? report, String label) {
  if (report == null) return null;
  const lead = r'^\s*(?:[-*•>|]\s*)*(?:\*\*)?';
  final n = RegExp.escape(label);
  final explicit = RegExp(
    '$lead(?:(?:acceptance\\s+)?criteri(?:on|a)\\s*|ac\\s*|#)\\(?$n\\b',
    caseSensitive: false,
  );
  final numbered = RegExp('$lead\\(?$n(?:[.):]|\\*\\*|\\s+[-–—:])');
  var inCriteria = false;
  for (final line in report.split('\n')) {
    if (explicit.hasMatch(line)) return clip(redact(line.trim()), 300);
    if (inCriteria && numbered.hasMatch(line)) {
      return clip(redact(line.trim()), 300);
    }
    if (_heading.hasMatch(line) && !_listItem.hasMatch(line)) {
      inCriteria = _criteriaHeading.hasMatch(line);
    }
  }
  return null;
}

/// What the bridge can check for a criterion, chosen from the artifacts
/// it names. Anything else is left to the independent review.
Set<String> checkKinds(String text, String? statusFile) {
  final t = text.toLowerCase();
  final status = statusFile?.split('/').last.toLowerCase();
  return {
    if (status != null && t.contains(status)) 'status_file',
    if (RegExp(r'\btests?\b').hasMatch(t)) 'tests',
    if (RegExp(r'\banaly[sz]').hasMatch(t)) 'analyze',
    if (RegExp(r'\bformat').hasMatch(t)) 'format',
  };
}

/// Each criterion with three separate tracks: what Claude claimed (its
/// own words, unverified), what the bridge verified from its own evidence
/// (only for the artifacts it can check, with the exact basis), and the
/// independent ChatGPT review. A criterion is never shown as accepted
/// unless ChatGPT recorded that acceptance was met.
List<Map<String, Object?>> criteriaStatus({
  required List<Criterion> criteria,
  required bool ended,
  required String? finalReport,
  required String? statusFile,
  required bool? statusChanged,
  required bool statusEdited,
  required List<Map<String, Object?>> checks,
  required List<Map<String, Object?>> unresolved,
  required Map? review,
}) => [
  for (final c in criteria)
    {
      'id': c.id,
      'label': c.label,
      'text': redact(c.text),
      'claude': _claude(finalReport, c.label),
      'bridge': _bridge(
        checkKinds(c.text, statusFile),
        ended: ended,
        statusFile: statusFile,
        statusChanged: statusChanged,
        statusEdited: statusEdited,
        checks: checks,
        unresolved: unresolved,
      ),
      'review': _review(ended, review),
    },
];

Map<String, Object?> _claude(String? report, String label) {
  if (report == null) {
    return {'state': 'not_reported', 'note': 'The agent has not reported yet.'};
  }
  final line = claimFor(report, label);
  return line == null
      ? {
          'state': 'not_addressed',
          'note':
              'The agent\'s final report has no explicit reference to this '
              'criterion; read the full report in Results.',
        }
      : {'state': 'claimed', 'excerpt': line};
}

Map<String, Object?> _bridge(
  Set<String> kinds, {
  required bool ended,
  required String? statusFile,
  required bool? statusChanged,
  required bool statusEdited,
  required List<Map<String, Object?>> checks,
  required List<Map<String, Object?>> unresolved,
}) {
  if (kinds.isEmpty) {
    return {
      'state': 'not_checkable',
      'basis':
          'The bridge has no check for this criterion; only the independent '
          'review can establish it.',
    };
  }
  final parts = [
    for (final k in kinds)
      switch (k) {
        'status_file' => _statusPart(
          statusFile!,
          ended,
          statusChanged,
          statusEdited,
        ),
        'tests' => _testPart(ended, checks, unresolved),
        _ => _checkPart(k, checks),
      },
  ];
  final states = parts.map((p) => p.$1).toSet();
  return {
    'state': states.contains('failed')
        ? 'failed'
        : states.every((s) => s == 'verified')
        ? 'verified'
        : 'pending',
    'checks': kinds.toList(),
    'basis': parts.map((p) => p.$2).join(' '),
    'scope':
        'Only the named artifacts are checked, not every condition in the '
        'criterion.',
  };
}

(String, String) _statusPart(
  String file,
  bool ended,
  bool? changed,
  bool edited,
) {
  if (changed == true) {
    return ('verified', '$file changed (bridge before/after snapshot).');
  }
  if (ended && changed == false) {
    return ('failed', '$file did not change (bridge snapshot).');
  }
  return (
    'pending',
    edited
        ? '$file was edited; the bridge confirms it from its final snapshot.'
        : '$file not changed yet.',
  );
}

(String, String) _testPart(
  bool ended,
  List<Map<String, Object?>> checks,
  List<Map<String, Object?>> unresolved,
) {
  final tests = checks.where((c) => c['kind'] == 'test').toList();
  final passed = tests.where((c) => c['status'] == 'passed').length;
  final failing = unresolved.where((c) => c['kind'] == 'test').toList();
  final inherited = failing.where(inheritedOnly).length;
  final open = failing.length - inherited;
  if (open > 0) {
    return (
      'failed',
      '$open test run(s) failed without a later verified pass'
          '${_baselineNote(failing)}.',
    );
  }
  final note = inherited == 0
      ? ''
      : ' $inherited run(s) failed only on the verified baseline failures.';
  if (passed == 0) {
    return ('pending', 'No verified passing test run yet.$note');
  }
  return (
    ended ? 'verified' : 'pending',
    '$passed verified passing test run(s), no unresolved new failures.$note'
        '${ended ? '' : ' Final once the run ends.'}',
  );
}

(String, String) _checkPart(String kind, List<Map<String, Object?>> checks) {
  final runs = checks
      .where(
        (c) =>
            c['kind'] == 'validate' &&
            '${c['command']}'.contains(kind) &&
            (c['status'] == 'passed' || c['status'] == 'failed'),
      )
      .toList();
  if (runs.isEmpty) return ('pending', 'No verified $kind run yet.');
  final last = runs.last;
  return last['status'] == 'passed'
      ? (
          'verified',
          'Latest $kind run passed (${last['basis'] ?? 'verified'}).',
        )
      : ('failed', 'Latest $kind run failed (${last['basis'] ?? 'verified'}).');
}

/// A failing run that an audited explanation bound to retained baseline evidence. A configured name list that merely matches
/// the failing names is only an unverified claim and never makes a run "inherited".
bool inheritedOnly(Map<String, Object?> c) =>
    (c['resolution'] as Map?)?['classification'] == 'known_baseline';

String _baselineNote(List<Map<String, Object?>> failing) {
  final configured = failing.any(
    (c) =>
        ((c['artifact'] as Map?)?['baseline'] as Map?)?['configured'] == true,
  );
  return configured
      ? ''
      : '; whether they are inherited failures is not verified (no baseline '
            'comparison)';
}

Map<String, Object?> _review(bool ended, Map? review) {
  const scope =
      'ChatGPT records acceptance for the whole assignment, not per criterion.';
  if (!ended) return {'state': 'not_finished', 'note': scope};
  final status = review?['status'];
  if (status == null || status == 'not_reviewed') {
    return {'state': 'awaiting', 'note': scope};
  }
  final met = review!['acceptance_met'];
  return {
    'state': status == 'needs_correction' || met == false
        ? 'not_met'
        : met == true
        ? 'accepted'
        : 'reviewed',
    'at': review['at'],
    'note': scope,
  };
}
