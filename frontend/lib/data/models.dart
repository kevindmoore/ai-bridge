import 'dart:convert';

typedef Json = Map<String, dynamic>;

/// A short action label. A rationale, confirmation sentence or raw operation text is never a
/// button label: anything long or sentence-like falls back to the outcome's plain verb.
String actionLabel(Json action) {
  final label = text(action['label']).trim();
  final short =
      label.isNotEmpty &&
      label.length <= 40 &&
      !label.contains('\n') &&
      !label.endsWith('.');
  if (short) return label;
  return switch (text(action['outcome'])) {
    'approve' => 'Approve',
    'reject' => 'Reject',
    'defer' => 'Decide later',
    'close' => 'No longer needed',
    _ => 'Choose this option',
  };
}

/// What the Bridge said about a refused or failed owner action, as an instruction the owner can act on.
String decisionErrorMessage(String message) {
  final s = message.toLowerCase();
  if (s.contains('is not offered')) {
    return 'That choice is no longer offered for this decision. Nothing was recorded. Go back and refresh to see the current choices.';
  }
  if (s.contains('changed since it was shown') ||
      s.contains('changed elsewhere') ||
      s.contains('confirmation does not match')) {
    return 'This decision changed after it was shown. Nothing was recorded. Go back and refresh to see the current choices.';
  }
  return message;
}

Json object(dynamic v) =>
    v is Map ? Map<String, dynamic>.from(v) : <String, dynamic>{};
List<Json> objects(dynamic v) =>
    v is List ? v.whereType<Map>().map(object).toList() : [];
String text(dynamic v, [String fallback = '']) => v is String ? v : fallback;
String identity(dynamic v) => jsonEncode(v);

String agentDisplayName(String? agentId) {
  if (agentId == null) return 'Agent';
  switch (agentId.trim().toLowerCase()) {
    case 'claude':
      return 'Claude Code';
    case 'agy':
      return 'Antigravity (AGY)';
    case 'codex':
      return 'Codex';
    case '':
      return 'Agent';
    default:
      return agentId.trim();
  }
}

class Execution {
  Execution(this.raw);
  final Json raw;
  String get id => text(raw['id']);
  String get title => text(raw['objective'], 'Untitled work');
  String get state => text(raw['lifecycle'], text(raw['state']));
  bool get active => ['queued', 'running', 'finalizing'].contains(state);
  String get review => text(raw['review_status']);
  String? get startedAt =>
      raw['started_at'] is String ? raw['started_at'] as String : null;
  String? get finishedAt =>
      raw['finished_at'] is String ? raw['finished_at'] as String : null;
  bool get cancelled => raw['owner_cancelled'] == true || state == 'cancelled';
  String get agent => text(raw['agent'], 'claude');
  String get requestedModel =>
      text(raw['requested_model'], text(raw['model']));
  String get reportedModel => text(raw['reported_model'], 'unverified');

  String get agentDisplayNameText {
    final a = raw['agent'];
    if (a is String && a.trim().isNotEmpty) {
      return agentDisplayName(a);
    }
    final m = text(raw['model'], text(raw['requested_model'])).toLowerCase();
    if (m.startsWith('claude')) return 'Claude Code';
    if (m.startsWith('gemini') || m.startsWith('gpt-oss')) return 'Antigravity (AGY)';
    return 'Agent';
  }

  bool get isModelVerified {
    final rep = raw['reported_model'];
    return rep is String && rep.trim().isNotEmpty && rep != 'unverified';
  }

  String get modelDisplay {
    final rep = raw['reported_model'];
    if (rep is String && rep.trim().isNotEmpty && rep != 'unverified') {
      return rep.trim();
    }
    final req = requestedModel.trim();
    if (req.isNotEmpty) return req;
    return 'Model not recorded';
  }

  String get modelLabel => isModelVerified ? 'Model' : 'Requested model';

  /// Whether an agent or a model is actually recorded on this row; the overview list omits both, and a label is shown
  /// only for what is recorded.
  bool get hasAgent => raw['agent'] is String && (raw['agent'] as String).trim().isNotEmpty;
  bool get hasModel => isModelVerified || requestedModel.trim().isNotEmpty;

  /// How this run relates to the run before it, as the Bridge recorded it at launch: `correction` re-works the
  /// predecessor after its review, `next` follows it. Empty when no link is recorded.
  Json get milestone => object(raw['milestone']);
  String get continuationKind => text(milestone['continuation_kind'], text(object(raw['continuation'])['kind']));
  String get predecessorId =>
      text(milestone['predecessor_execution_id'], text(raw['follows_execution_id']));
  bool get isCorrection => continuationKind == 'correction' && predecessorId.isNotEmpty;

  /// The Bridge's one run state for this execution (2026-11-24): `held` (accepted, not started) with its reason, who
  /// acts next, the action and an optional exact command; empty from an older Bridge.
  Json get runStatus => object(raw['run_status']);
  bool get held => text(runStatus['state']) == 'held';
  String get heldReason => text(runStatus['held_reason']);

  String? get modelNote => isModelVerified
      ? 'Verified by agent stream'
      : (requestedModel.trim().isNotEmpty ? 'Not independently verified' : null);
}

class Project {
  Project(this.raw)
    : executions = objects(raw['executions']).map(Execution.new).toList();
  final Json raw;
  final List<Execution> executions;
  String get id => text(raw['id']);
  String get name => text(raw['name'], id);
  String get automation => text(object(raw['automation'])['state'], 'enabled');
  bool get autonomous => object(raw['autonomy'])['enabled'] == true;
  Execution? get active => executions.where((e) => e.active).firstOrNull;

  /// The newest finished execution by its recorded creation time. The server lists newest first
  /// (ExecutionManager.recent), but the choice is made explicitly so a reordered list cannot change it;
  /// entries without a timestamp keep the server's order.
  Execution? get latestResult {
    Execution? best;
    for (final e in executions) {
      if (e.active) continue;
      if (best == null) {
        best = e;
        continue;
      }
      final a = text(e.raw['created_at']), b = text(best.raw['created_at']);
      if (a.isNotEmpty && b.isNotEmpty && a.compareTo(b) > 0) best = e;
    }
    return best;
  }
}

class Overview {
  Overview(this.raw)
    : projects = objects(raw['projects']).map(Project.new).toList();
  final Json raw;
  final List<Project> projects;
  bool get readOnly => raw['read_only'] == true;
  bool get allowLaunch =>
      raw['allow_launch'] == true &&
      (!readOnly ||
          owner && object(raw['capabilities'])['task_creation'] == true);
  bool get owner =>
      object(raw['authentication'])['state'] == 'authenticated_owner' &&
      object(raw['authentication'])['role'] == 'owner';
  bool get canManageAutomation =>
      !readOnly ||
      owner && object(raw['capabilities'])['automation_controls'] == true;
  bool get canApprove =>
      object(raw['capabilities'])['proposal_approvals'] == true ||
      !readOnly && allowLaunch;
  bool get canDecide =>
      object(raw['capabilities'])['owner_decisions'] == true || !readOnly;
  bool get allowStop =>
      raw['allow_stop'] == true &&
      (!readOnly ||
          owner && object(raw['capabilities'])['execution_stop'] == true);
}

class Review {
  Review(this.raw);
  final Json raw;
  String get executionId => text(raw['execution_id']);
  String get project => text(raw['project']);
  String get status => text(raw['status'], 'not_reviewed');
  Json get decision => object(raw['decision']);
  String get explanation => text(
    decision['note'],
    'No independent reviewer explanation has been recorded.',
  );
  bool? get accepted => decision['acceptance_met'] is bool
      ? decision['acceptance_met'] as bool
      : null;
  bool get rejectedExperiment =>
      raw['engineering_outcome'] == 'valid_rejected_experiment';
  Json get evidenceFollowup => object(raw['evidence_followup']);
  List<String> get issues =>
      (decision['open_issues'] is List
              ? decision['open_issues'] as List
              : const [])
          .map((x) => '$x')
          .toList();
  String get verdict => rejectedExperiment
      ? 'Valid experiment; candidate rejected'
      : status == 'needs_correction'
      ? 'Needs correction'
      : accepted == true
      ? 'Accepted'
      : accepted == false
      ? 'Not accepted'
      : 'Awaiting independent review';
}

class Assignment {
  Assignment(this.raw);
  final Json raw;
  String get id => text(raw['proposal_id']);
  String get objective => text(raw['objective'], 'No objective recorded');
  String get instructions => text(raw['assignment']);
  String get criteria => text(raw['acceptance_criteria']);
  String get predecessor => text(raw['follows_execution_id']);
  String get state => text(raw['status'], 'planned');
  String get executionId => text(raw['execution_id']);
  String get agent => text(raw['agent'], 'claude');
  String get agentDisplayNameText => agentDisplayName(raw['agent'] as String?);
  String get model => text(raw['model']);
  String get effort => text(raw['effort']);
}

class Automation {
  Automation(this.raw);
  final Json raw;
  String get project => text(raw['project']);
  String get state => text(raw['state'], 'enabled');
  Json get continuation => object(raw['continuation']);
  Json get taskTypes => object(raw['task_types']);
  Assignment? get assignment => raw['planned_assignment'] is Map
      ? Assignment(object(raw['planned_assignment']))
      : null;
  Json get authority => object(raw['autonomous_development']);
  String get blocker {
    final why = text(
      object(continuation['planned'])['launch_blocked_because'],
      text(continuation['blocked_because']),
    );
    final actor = text(continuation['blocked_actor']);
    return why.isEmpty || actor.isEmpty ? why : '$why (responsible: $actor)';
  }
}

class OwnerDecision {
  OwnerDecision(this.raw);
  final Json raw;
  String get project => text(raw['project']);
  String get id => text(raw['id']);
  String get title =>
      text(summary['title'], text(raw['title'], 'Owner decision required'));
  String get why => text(raw['why']);
  String get version => text(raw['version']);
  List<Json> get actions => objects(raw['actions']).map((a) {
    final option = objects(raw['options'])
        .where((o) => o['id'] == a['option'])
        .firstOrNull;
    final label = text(a['label']);
    return {
      ...a,
      if (a['title'] == null && option != null) 'title': option['label'],
      if (a['outcome'] == 'defer')
        'label': 'Decide later'
      else if (RegExp(r'^Choose [A-E0-9]+$').hasMatch(label) && option != null)
        'label': 'Choose: ${text(option['label'])}',
    };
  }).toList();

  /// What the owner is actually offered. A stale view differs from the live
  /// decision in this fingerprint even when the stored version did not change.
  String get fingerprint => jsonEncode([
    title,
    for (final a in objects(raw['actions']))
      [a['outcome'], a['option'], a['label'], a['confirmation']],
  ]);
  Json get summary => object(raw['summary']);
  String get explanation => text(
    summary['explanation'],
    'The reviewer has requested your decision before dependent work can proceed.',
  );
  List<String> get evidence {
    final sentences = summary['evidence'] is List
        ? (summary['evidence'] as List)
              .whereType<String>()
              .where((s) => s.trim().isNotEmpty)
              .toList()
        : <String>[];
    return sentences.isNotEmpty
        ? sentences
        : [
            'A concise evidence summary was not recorded. Review the original evidence in Technical details before choosing.',
          ];
  }

  String get authorization => text(
    summary['authorization'],
    'Only the selected action and its recorded scope apply. Other protected operations retain their applicable approval requirements.',
  );

  /// Set when a later accepted run in the same project covers the same work. Only a suggestion.
  String get outOfDateNote => raw['may_be_out_of_date'] == true ? text(raw['out_of_date_note']) : '';

  /// A decision is open unless the server says otherwise (older servers sent no flag).
  bool get isOpen => raw['needs_owner'] is bool
      ? raw['needs_owner'] as bool
      : raw['open'] is bool
      ? raw['open'] as bool
      : actions.isNotEmpty;

  /// The owner's approval is recorded but did not name which offered option it selected (a legacy generic approval).
  /// It stays recorded as it was; only the selection is missing.
  bool get isSelectionPending => raw['selection_pending'] == true;
  Json get selection => object(raw['selection']);

  /// Where the work stands now that this decision was saved (server-computed
  /// from current state; empty for an open decision or an older execution).
  Json get after => object(raw['after']);

  /// Whether the request with [requestId] is already recorded in this decision's history: how a lost
  /// acknowledgment is told apart from a request that never committed.
  bool committedBy(String requestId) => objects(raw['history']).any(
    (h) => object(h['owner_action'])['request_id'] == requestId,
  );
  String get recommendation => text(object(summary['recommendation'])['text']);
  String get recommendedOption => text(
    object(summary['recommendation'])['option_id'],
    text(raw['recommended']),
  );
  String get blocked => text(summary['blocked'], text(raw['dependent_work']));
  String get mayContinue =>
      text(summary['may_continue'], text(raw['unrelated_work']));
  List<Json> get references =>
      objects(summary['references'])
          .where((r) => text(r['id']).isNotEmpty)
          .toList();
  List<Json> get separateIssues =>
      objects(summary['separate_issues'])
          .where((r) => text(r['text']).isNotEmpty)
          .toList();
  List<String> get limitations => summary['limitations'] is List
      ? (summary['limitations'] as List)
            .whereType<String>()
            .where((s) => s.trim().isNotEmpty)
            .toList()
      : <String>[];

  /// The reviewer's own operation wording, for decisions recorded without a structured summary.
  String get retainedOperation => text(
    object(summary['retained'])['operation'],
    summary.isEmpty ? text(raw['operation']) : '',
  );
  Json get recordedOutcome => object(raw['recorded_outcome']);
  String consequenceFor(Json action) => text(
    action['consequence'],
    summary['legacy_fallback'] == true
        ? text(object(raw['consequences'])[text(action['outcome'])])
        : '',
  );
}

/// Whole sentences of recorded prose, so a long paragraph reads as sentences without rewriting any of it.
List<String> sentencesOf(String value) => value.trim().isEmpty
    ? <String>[]
    : value
          .trim()
          .split(RegExp(r'(?<=[.!?])\s+(?=[A-Z])'))
          .where((s) => s.trim().isNotEmpty)
          .toList();

class OwnerScope {
  OwnerScope(this.raw);
  final Json raw;
  String get project => text(raw['project']);
  String get workspace => text(raw['workspace']);
  String get version => text(raw['autonomy_version']);
  Json get autonomy => object(raw['autonomy']);
  Json get effort => object(autonomy['development_effort']);
  Json get agentDefaults => object(raw['agent_defaults']);
  List<Json> get agentOptions => objects(raw['agent_options']);
  String get root => text(
    effort['root_execution_id'],
    text(objects(raw['roots']).firstOrNull?['id']),
  );
  List<String> get exclusions =>
      (raw['protected_exclusions'] is List
              ? raw['protected_exclusions'] as List
              : const [])
          .map((x) => '$x')
          .toList();
}

/// Validates streamed progress at the data boundary. Only the shapes the screens read are
/// accepted; anything else is dropped and named in [problems] by path (never by value).
class ProgressData {
  ProgressData(this.value, this.problems);
  final Json value;
  final List<String> problems;
}

ProgressData sanitizeProgress(Json raw) {
  try {
    return _sanitizeProgress(raw);
  } catch (_) {
    return ProgressData(
      {
        'execution': <String, dynamic>{},
        'activity': <String, dynamic>{},
        'progress': <String, dynamic>{},
        'metrics': <String, dynamic>{},
        'delivery': <String, dynamic>{},
        'subagents': <Json>[],
        'engineering': <String, dynamic>{},
      },
      ['progress could not be validated'],
    );
  }
}

ProgressData _sanitizeProgress(Json raw) {
  final problems = <String>[];
  final out = <String, dynamic>{};
  Json map(String key, dynamic v) {
    if (v == null) return {};
    if (v is Map) return Map<String, dynamic>.from(v);
    problems.add('$key is not an object');
    return {};
  }

  for (final key in [
    'execution',
    'activity',
    'progress',
    'metrics',
    'delivery',
  ]) {
    out[key] = map(key, raw[key]);
  }
  final sub = raw['subagents'];
  if (sub == null || sub is List) {
    out['subagents'] = objects(sub);
    if (sub is List && sub.any((x) => x is! Map)) {
      problems.add('subagents has non-object entries');
    }
  } else {
    problems.add('subagents is not a list');
    out['subagents'] = <Json>[];
  }
  final g = map('engineering', raw['engineering']);
  if (g.isNotEmpty) {
    final counts = g['counts'];
    if (counts != null && counts is! Map) {
      problems.add('engineering.counts is not an object');
      g['counts'] = {};
    } else if (counts is Map) {
      g['counts'] = {
        for (final e in counts.entries)
          '${e.key}': e.value is num ? e.value : 0,
      };
      if (counts.values.any((v) => v is! num)) {
        problems.add('engineering.counts has non-numeric entries');
      }
    }
    final ms = g['milestones'];
    if (ms != null && ms is! List) {
      problems.add('engineering.milestones is not a list');
      g['milestones'] = <Json>[];
    } else if (ms is List) {
      final seen = <String>{};
      final cleaned = <Json>[];
      var n = 0;
      for (final m in ms) {
        if (m is! Map) {
          problems.add('engineering.milestones has a non-object entry');
          continue;
        }
        final item = Map<String, dynamic>.from(m);
        var id = text(item['id']);
        if (id.isEmpty || !seen.add(id)) {
          problems.add('engineering.milestones has a missing or duplicate id');
          id = 'milestone-${n++}-${seen.length}';
          seen.add(id);
          item['id'] = id;
        }
        cleaned.add(item);
      }
      g['milestones'] = cleaned;
    }
    final rc = g['remaining_criteria'];
    if (rc != null && rc is! List) {
      problems.add('engineering.remaining_criteria is not a list');
      g.remove('remaining_criteria');
    }
    final ev = g['evaluation'];
    if (ev != null && ev is! Map) {
      problems.add('engineering.evaluation is not an object');
      g['evaluation'] = <String, dynamic>{};
    } else if (ev is Map) {
      final copy = Map<String, dynamic>.from(ev);
      if (copy['groups'] != null && copy['groups'] is! Map) {
        problems.add('engineering.evaluation.groups is not an object');
        copy['groups'] = <String, dynamic>{};
      }
      g['evaluation'] = copy;
    }
  }
  out['engineering'] = g;
  return ProgressData(out, problems);
}
