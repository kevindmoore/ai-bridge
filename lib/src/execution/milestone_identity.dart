import 'execution.dart';

/// The engineering milestone ("Cycle 79") an execution belongs to.
///
/// Four numbers are deliberately kept apart and never derived from one
/// another:
/// - the engineering milestone number (supplied with the assignment),
/// - the correction attempt within that milestone,
/// - the Bridge's execution count (how many executions were started),
/// - the batch cycle ("2 of 3") of an approved batch.
///
/// A number is shown only when it was supplied explicitly or can be read
/// unambiguously from the recorded objective; otherwise the display falls
/// back to the assignment's name and execution id.
class MilestoneIdentity {
  MilestoneIdentity({
    this.number,
    this.name,
    this.correctionAttempt,
    required this.source,
    required this.executionId,
    this.objective,
    this.continuationKind,
    this.predecessorExecutionId,
    this.noun = 'Milestone',
  });

  /// What the project calls a numbered milestone ("Cycle", "Phase", ...).
  final String noun;

  final int? number;
  final String? name;
  final int? correctionAttempt;

  /// "explicit", "inherited_correction", "inferred_from_objective" or
  /// "none" (no reliable identity).
  final String source;
  final String executionId;
  final String? objective;
  final String? continuationKind;
  final String? predecessorExecutionId;

  /// "Cycle 79", "Cycle 79 — Correction 1", the explicit name, or the
  /// execution id when nothing reliable is known.
  String get label {
    final base = number != null
        ? '$noun $number'
        : (name != null && name!.isNotEmpty ? name! : executionId);
    return correctionAttempt == null
        ? base
        : '$base — Correction $correctionAttempt';
  }

  /// The title line under the label: the milestone name when it adds to it.
  String? get title =>
      name != null && name!.isNotEmpty && number != null ? name : null;

  Map<String, Object?> toJson() => {
    'milestone_number': number,
    'milestone_name': name,
    'correction_attempt': correctionAttempt,
    'label': label,
    'title': title,
    'source': source,
    'execution_id': executionId,
    'objective': objective,
    'continuation_kind': continuationKind,
    'predecessor_execution_id': predecessorExecutionId,
  };

  /// Resolves [e]'s identity. [lookup] finds a predecessor by id. [noun]
  /// and [legacyPattern] come from the project's configuration
  /// (`milestone_noun`, `legacy_milestone_pattern`); without a pattern a
  /// number is never read out of free text.
  static MilestoneIdentity of(
    Execution e,
    Execution? Function(String) lookup, {
    String noun = 'Milestone',
    RegExp? legacyPattern,
  }) {
    final kind = e.continuation?['kind'] as String?;
    var number = e.milestoneNumber;
    var name = e.milestoneName;
    var attempt = e.correctionAttempt;
    var source = number != null || (name != null && name.isNotEmpty)
        ? 'explicit'
        : 'none';
    final pred = e.followsExecutionId == null
        ? null
        : lookup(e.followsExecutionId!);
    if (kind == 'correction' && pred != null) {
      final p = of(pred, lookup, noun: noun, legacyPattern: legacyPattern);
      // A correction belongs to the milestone it corrects.
      if (number == null && name == null && p.source != 'none') {
        number = p.number;
        name = p.name;
        source = p.source == 'explicit' ? 'inherited_correction' : p.source;
      }
      attempt ??= (p.correctionAttempt ?? 0) + 1;
    }
    if (number == null && name == null && legacyPattern != null) {
      final inferred = inferNumber(e.objective, legacyPattern);
      if (inferred != null) {
        number = inferred;
        source = 'inferred_from_objective';
      }
    }
    return MilestoneIdentity(
      number: number,
      name: name,
      correctionAttempt: attempt,
      source: source,
      executionId: e.id,
      objective: e.objective,
      continuationKind: kind,
      predecessorExecutionId: e.followsExecutionId,
      noun: noun,
    );
  }

  /// The number [pattern] (one capture group) finds in [text] when exactly
  /// one distinct number matches; null when none or several do (ambiguous
  /// titles are never guessed).
  static int? inferNumber(String? text, RegExp pattern) {
    if (text == null) return null;
    final found = {
      for (final m in pattern.allMatches(text)) ?int.tryParse(m.group(1) ?? ''),
    };
    return found.length == 1 ? found.first : null;
  }
}
