import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../config.dart';
import '../execution/execution.dart';
import '../log.dart';
import '../security/redact.dart';
import 'decisions.dart';
import 'owner_authorizations.dart';
import 'decision_presentation.dart';

/// An owner action that no longer applies: the decision changed since it
/// was shown, or it was already handled elsewhere. [current] is its present
/// form, shown instead of overwriting it.
class DecisionConflict implements Exception {
  DecisionConflict(this.message, this.current);
  final String message;
  final Map<String, Object?> current;
  @override
  String toString() => message;
}

/// What the owner may submit, and how each surface names its origin.
const ownerOutcomes = {'approve', 'choose', 'reject', 'defer', 'close'};

/// The Owner Approval Center: one view of the owner decisions reviews
/// raised, and the owner's actions on them, shared by the Bridge Monitor
/// and ChatGPT (list_owner_decisions, get_owner_decision,
/// submit_owner_decision). It keeps no state of its own: every read is the
/// [UserDecisions] store evaluated, and every action is recorded there
/// (judgments, declines and deferrals in the decision's history; a
/// protected operation's approval as an [OwnerAuthorizations] grant bound
/// to the decision, through the same `authorizeDecision` rules).
///
/// Every action names the version it was offered: a decision that changed
/// or was handled elsewhere meanwhile is refused with its current form
/// ([DecisionConflict]), and a repeated submission (same `request_id`)
/// returns the recorded result. Approving a protected operation authorizes
/// exactly its stated operation and never marks it done: an authorized
/// plan that names it still has to complete, verified by the Bridge.
class OwnerDecisionCenter {
  OwnerDecisionCenter(
    this.decisions, {
    this.approvalCenterUrl,
    this.authorizationsLocalOnly = false,
  });

  final UserDecisions decisions;

  /// Where the owner opens the Approval Center.
  final String? approvalCenterUrl;

  /// `resume_requires_local`: protected operations are authorized only on
  /// the Mac (local CLI or the local dashboard).
  final bool authorizationsLocalOnly;

  BridgeConfig get config => decisions.config;

  // ---------------------------------------------------------------- reads

  /// Every decision of every project (or of [project]), presented, with
  /// the open ones grouped for the owner.
  Map<String, Object?> overview({String? project}) {
    final all = [
      for (final p in config.activeProjects)
        if (project == null || p.id == project)
          for (final d in decisions.forProject(p.id)) present(d),
    ];
    final open = [
      for (final d in all)
        if (d['needs_owner'] == true) d,
    ];
    return {
      'pending_count': open.length,
      'needs_decision': open,
      'history': [
        for (final d in all)
          if (d['needs_owner'] != true) d,
      ],
      'approval_center_url': approvalCenterUrl,
    };
  }

  /// Open decisions per project, from the stored records only (cheap: the
  /// dashboard overview asks often).
  Map<String, int> pendingCounts() => {
    for (final p in config.activeProjects)
      p.id: decisions
          .stored(p.id)
          .where((d) => unresolvedDecisionStates.contains(d['state']))
          .length,
  };

  /// Changes when any stored decision does (its history or its
  /// authorization) or when the choices an open decision offers change
  /// (the reviewer can amend the review it is presented from), for the
  /// dashboard to reload.
  String signature() => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            for (final p in config.activeProjects)
              for (final d in decisions.stored(p.id))
                [
                  d['id'],
                  unresolvedDecisionStates.contains(d['state'])
                      ? present(d)['version']
                      : versionOf(d, _grant(d)),
                ],
          ]),
        ),
      )
      .toString()
      .substring(0, 16);

  final _changes = StreamController<String>.broadcast();

  /// The id of each decision an owner action changed.
  Stream<String> get changes => _changes.stream;

  /// One decision, presented, or null.
  Map<String, Object?>? get(String projectId, String id) {
    final d = decisions
        .forProject(projectId)
        .where((d) => d['id'] == id)
        .firstOrNull;
    return d == null ? null : present(d);
  }

  /// The owner-facing form of an evaluated decision.
  Map<String, Object?> present(Map<String, Object?> d) {
    final projectId = '${d['project']}';
    final project = config.project(projectId);
    final op = '${d['operation'] ?? ''}';
    final cat = category(d);
    final open = unresolvedDecisionStates.contains(d['state']);
    final parsedOptions = cat == 'judgment' ? parseOptions(op) : const <Map>[];
    final review = _review(d);
    final history = [
      for (final h in (d['history'] as List?) ?? const []) (h as Map),
    ];
    final deferral = open
        ? history.lastWhere(
            (h) => h['deferred'] == true,
            orElse: () => const {},
          )
        : const {};
    final resolution = open
        ? null
        : history.lastWhere(
            (h) => h['owner_action'] != null || h['user_request'] != null,
            orElse: () => const {},
          );
    final title = decisionTitle(op);
    final blocks = [for (final b in (d['blocks'] as List?) ?? const []) '$b'];
    final running = decisions.manager.activeFor(projectId);
    final planned = d['authorization'] is List;
    final summary = decisionSummary(
      {...d, 'project_name': project?.name ?? projectId},
      review,
      cat,
      parsedOptions,
      retainedTitle: title,
    );
    // Options the decision text itself states (and which the summary may only
    // decorate, never extend) stay authoritative. When the text states no
    // usable choices, a structured summary's explicit options are the choices;
    // prose is never split to invent them.
    final options = cat == 'judgment'
        ? (parsedOptions.length >= 2
              ? parsedOptions
              : (structuredOptions(summary) ?? parsedOptions))
        : const <Map>[];
    final structured = summary['legacy_fallback'] != true;
    final selection = selectionOf(d, options);
    final selectionPending = selection['state'] == 'selection_pending';
    final actions = selectionPending
        ? [
            for (final o in options)
              decisionAction(
                {
                  'outcome': 'choose',
                  'option': '${o['id']}',
                  'label': 'Choose ${o['id']}',
                  'confirmation':
                      'Record which option you selected for "${summary['title']}": '
                      'option ${o['id']}, ${o['label']}. Your earlier approval is '
                      'kept as recorded; this only names the option. It authorizes no '
                      'protected operation.',
                },
                summary,
                options,
                cat,
              ),
          ]
        : open
        ? _actions(
            d,
            cat,
            options,
            structured && '${summary['title']}'.isNotEmpty
                ? '${summary['title']}'
                : title,
            op,
            planned,
          ).map((a) => decisionAction(a, summary, options, cat)).toList()
        : <Map<String, Object?>>[];
    final e = decisions.manager.get('${d['execution_id']}');
    final record = e == null ? null : decisions.recordOf(e);
    final later = open ? laterAcceptedRun(d) : null;
    final consequences = {
      ..._consequences(cat, planned),
      if (options.length >= 2 && cat == 'judgment')
        'choose': summary['authorization'],
    };
    return {
      'id': d['id'],
      'project': projectId,
      'project_name': project?.name ?? projectId,
      'title': summary['title'],
      'summary': summary,
      'category': cat,
      'kind': d['kind'],
      'state': d['state'],
      'state_label': _stateLabel('${d['state']}', deferral.isNotEmpty),
      'open': open,
      'needs_owner': open || selectionPending,
      'operation': op,
      'why': review?['note'] ?? op,
      'open_issues': review?['open_issues'],
      'execution_id': d['execution_id'],
      'requested_at': d['raised_at'],
      'options': options,
      'selection': selection,
      'selection_pending': selectionPending,
      'recommended':
          ((summary['recommendation'] as Map?)?['option_id'] != null &&
              options.any(
                (o) =>
                    o['id'] == (summary['recommendation'] as Map)['option_id'],
              ))
          ? (summary['recommendation'] as Map)['option_id']
          : options
                .where((o) => o['recommended'] == true)
                .map((o) => o['id'])
                .firstOrNull,
      'consequences': {
        for (final entry in consequences.entries)
          if (actions.any((a) => a['outcome'] == entry.key))
            entry.key: entry.value,
      },
      'dependent_work': blocks.isNotEmpty
          ? 'Blocks only work that performs: '
                '${blocks.map((b) => protectedCategories[b] ?? b).join('; ')}.'
          : 'Blocks only assignments that name it (depends_on_decisions)'
                '${d['kind'] == 'judgment' ? ' and corrections of the work it is about' : ' and the continuation of ${d['execution_id']} that asks for it'}.',
      'unrelated_work': running != null
          ? 'Continuing: ${running.id} is running now; independent work is '
                'never blocked by this decision.'
          : 'Not blocked: independent work continues without this decision '
                '(no execution is running right now).',
      'unresolved': d['unresolved'],
      'deferred': deferral.isEmpty ? null : deferral,
      // The owner's action as recorded, stated at the decision's current
      // state (an approval entry written before 2026-11-14 says "pending"
      // although it authorized the operation); the entry's own value stays
      // in `recorded_state` and, unchanged, in `history`.
      'resolution': resolution == null || resolution.isEmpty
          ? null
          : resolution['state'] == d['state']
          ? resolution
          : {
              ...resolution,
              'state': d['state'],
              'recorded_state': resolution['state'],
            },
      // The outcome exactly as recorded: shown on a closed decision and never
      // reinterpreted. Null while the decision is open.
      'recorded_outcome': resolution == null || resolution.isEmpty
          ? null
          : {
              'state': d['state'],
              'label': switch ((resolution['owner_action']
                  as Map?)?['outcome']) {
                'reject' => 'Rejected by the owner',
                'close' => 'Closed by the owner: no longer needed',
                'approve' => 'Approved by the owner',
                'choose' => 'An option was chosen by the owner',
                _ => _stateLabel('${d['state']}', false),
              },
              'outcome': (resolution['owner_action'] as Map?)?['outcome'],
              'at': resolution['at'],
              'by': resolution['by'],
              'owner_request': resolution['user_request'],
              if ((resolution['owner_action'] as Map?)?['outcome'] == 'choose')
                'chosen': resolution['decision'],
            },
      'owner_authorization': d['owner_authorization'],
      // Only a suggestion: the decision stays open until the owner decides.
      'may_be_out_of_date': open && later != null,
      'out_of_date_note': open && later != null
          ? 'A later accepted run in this project continues this same work, '
                'so this decision may be out of date. This is only a '
                'suggestion: it stays open until you decide, and "No longer '
                'needed" is yours to choose.'
          : null,
      'notification': _notification(d),
      'actions': actions,
      'version': offerVersion(
        versionOf(d, _grant(d)),
        '${summary['title']}',
        options,
        actions,
      ),
      'history': history,
      'technical_details': {
        'decision_record': d,
        'review': review,
        'execution_id': d['execution_id'],
        'later_accepted_execution': later,
        'review_at': d['review_at'],
        'requested_at': d['raised_at'],
        'finished_at': record?['finished_at'],
        'verification': record?['verification'],
        'test_results': record?['change_aware_testing'],
        'errors': record?['errors'],
        'unresolved_items': record?['unresolved_items'],
        'evidence_refs': record?['evidence_refs'],
      },
    };
  }

  /// The id of a later accepted run of the same project that continues the work [d] was raised for, or null. It
  /// is the first execution in the chain of runs that follow the execution that raised [d] (each continuing the
  /// one before it) whose review is recorded as accepted with its acceptance criteria met. Only a hint for the
  /// owner: nothing is closed, changed or authorized because of it.
  String? laterAcceptedRun(Map<String, Object?> d) {
    final origin = decisions.manager.get('${d['execution_id']}');
    if (origin == null) return null;
    final all = decisions.manager.recent(origin.projectId, limit: null);
    final successors = <String, List<Execution>>{};
    for (final e in all) {
      final before = e.followsExecutionId;
      if (before != null) (successors[before] ??= []).add(e);
    }
    final seen = <String>{origin.id};
    final queue = [origin.id];
    final found = <Execution>[];
    while (queue.isNotEmpty) {
      for (final next in successors[queue.removeAt(0)] ?? const <Execution>[]) {
        if (!seen.add(next.id)) continue;
        queue.add(next.id);
        final review = decisions.recordOf(next)?['review'] as Map?;
        if (review?['status'] == 'reviewed' &&
            review?['acceptance_met'] == true) {
          found.add(next);
        }
      }
    }
    if (found.isEmpty) return null;
    found.sort((a, b) => a.createdAt.compareTo(b.createdAt));
    return found.first.id;
  }

  // ------------------------------------------------------------ close all

  /// What "close all open decisions" would close for [projectId] right now: every open decision that offers
  /// "no longer needed", the exact confirmation text listing
  /// them, and a version that changes when that list does.
  Map<String, Object?> closeAllPreview(String projectId) {
    final project = config.project(projectId);
    final items = <Map<String, Object?>>[];
    for (final d in decisions.forProject(projectId)) {
      final p = present(d);
      if (p['open'] != true) continue;
      final close = (p['actions'] as List)
          .cast<Map>()
          .where((a) => a['outcome'] == 'close')
          .firstOrNull;
      if (close == null) continue;
      items.add({
        'id': p['id'],
        'title': p['title'],
        'version': p['version'],
        'confirmation': close['confirmation'],
      });
    }
    items.sort((a, b) => '${a['id']}'.compareTo('${b['id']}'));
    final name = project?.name ?? projectId;
    final confirmation = items.isEmpty
        ? 'There are no open decisions to close for $name.'
        : 'Close all ${items.length} open decision${items.length == 1 ? '' : 's'} of $name as no longer needed: '
              '${[for (final (i, it) in items.indexed) '${i + 1}. ${it['title']}'].join('; ')}. '
              'Each moves to history as closed by the owner and its record is kept. '
              'Nothing is authorized and nothing is started.';
    return {
      'project': projectId,
      'project_name': name,
      'count': items.length,
      'items': items,
      'confirmation': confirmation,
      'version': sha256
          .convert(
            utf8.encode(
              jsonEncode([
                for (final it in items) [it['id'], it['version']],
              ]),
            ),
          )
          .toString()
          .substring(0, 16),
    };
  }

  /// Closes, in one confirmed action, exactly the decisions [closeAllPreview] listed. [expectedVersion] and
  /// [confirmation] are the ones the owner was shown: if the list changed since, or the text does not match,
  /// nothing is closed ([DecisionConflict]). Each decision is closed through [submit] with its own version and
  /// confirmation, so every identity, version and idempotency check of a single action applies; one that changed
  /// meanwhile is skipped and reported, never forced.
  Map<String, Object?> closeAll(
    String projectId, {
    required String expectedVersion,
    required String confirmation,
    required Map<String, Object?> caller,
    required String source,
    String? requestId,
    String? reason,
  }) {
    final preview = closeAllPreview(projectId);
    if (requestId != null && (preview['count'] as int) == 0) {
      final done = [
        for (final d in decisions.forProject(projectId))
          if (_recordedWithPrefix(d, '$requestId:')) '${d['id']}',
      ];
      if (done.isNotEmpty) {
        return {'project': projectId, 'unchanged': true, 'closed': done, 'skipped': const []};
      }
    }
    if (preview['version'] != expectedVersion || preview['count'] == 0) {
      throw DecisionConflict(
        'The open decisions of $projectId changed since the list was shown. '
        'Nothing was closed; review the list again.',
        preview,
      );
    }
    if (preview['confirmation'] != confirmation) {
      throw DecisionConflict(
        'The confirmation does not match the decisions now open; nothing was closed.',
        preview,
      );
    }
    final closed = <String>[];
    final skipped = <Map<String, Object?>>[];
    for (final it in (preview['items'] as List).cast<Map>()) {
      final id = '${it['id']}';
      try {
        final r = submit(
          projectId,
          id,
          outcome: 'close',
          expectedVersion: '${it['version']}',
          confirmation: '${it['confirmation']}',
          userRequest: 'Confirmed in the Bridge Monitor: $confirmation',
          caller: caller,
          source: source,
          requestId: requestId == null ? null : '$requestId:$id',
          comment: reason,
        );
        if (r['unchanged'] != true) closed.add(id);
      } on DecisionConflict catch (e) {
        skipped.add({'id': id, 'why': e.message});
      }
    }
    return {
      'project': projectId,
      'unchanged': closed.isEmpty,
      'closed': closed,
      'skipped': skipped,
    };
  }

  static bool _recordedWithPrefix(Map<String, Object?> d, String prefix) =>
      ((d['history'] as List?) ?? const []).any(
        (h) =>
            '${((h as Map)['owner_action'] as Map?)?['request_id']}'
                .startsWith(prefix),
      );

  /// `judgment` or `protected_operation`.
  static String category(Map<String, Object?> d) =>
      d['kind'] == 'judgment' ? 'judgment' : 'protected_operation';

  /// A short title: a leading label ("Production answer-path choice:"),
  /// else the first clause, at most about 120 characters.
  static String decisionTitle(String op) {
    final t = op.trim().replaceAll(RegExp(r'\s+'), ' ');
    final colon = t.indexOf(': ');
    if (colon > 8 && colon <= 70) return t.substring(0, colon);
    final end = RegExp(r'[.;](\s|$)|\s\(').firstMatch(t);
    final first = end != null && end.start >= 12
        ? t.substring(0, end.start)
        : t;
    if (first.length <= 120) return first;
    final cut = first.lastIndexOf(' ', 117);
    return '${first.substring(0, cut > 60 ? cut : 117)}…';
  }

  /// The explicit options of a structured decision summary (at least two with
  /// distinct ids and a title), or null. Never derived from prose. An option id
  /// may equal an outcome word (`defer`): an option is always submitted as
  /// outcome `choose` with its id, so the two can never be confused, and
  /// dropping all options because one id looked reserved lost the real choices.
  /// This is the one normalization of options and recommendation: the Monitor,
  /// `get_owner_decision`, submission, the audit history and continuation read it.
  static List<Map<String, Object?>>? structuredOptions(Map summary) {
    if (summary['legacy_fallback'] == true) return null;
    final raw = summary['options'];
    if (raw is! List) return null;
    final items = raw
        .whereType<Map>()
        .where(
          (o) =>
              '${o['id'] ?? ''}'.trim().isNotEmpty &&
              '${o['title'] ?? ''}'.trim().isNotEmpty,
        )
        .toList();
    if (items.length < 2 ||
        items.length != raw.length ||
        items.map((o) => '${o['id']}'.trim()).toSet().length != items.length) {
      return null;
    }
    final recommended = (summary['recommendation'] as Map?)?['option_id'];
    String detail(Map o, String key) => '${o[key] ?? ''}'.trim();
    return [
      for (final o in items)
        {
          'id': '${o['id']}'.trim(),
          'label': '${o['title']}'.trim(),
          'description': detail(o, 'description'),
          'button_label': detail(o, 'button_label'),
          'consequence': detail(o, 'consequence'),
          'authorizes': detail(o, 'authorizes'),
          'recommended':
              recommended != null &&
              '$recommended'.trim() == '${o['id']}'.trim(),
        },
    ];
  }

  /// Which option the owner's recorded action selected: `open` (undecided),
  /// `selected` (an authenticated `choose` named the option), `selection_pending`
  /// (a choice among [options] was approved without naming one: the legacy
  /// generic approval, whose option is never guessed or taken from the
  /// recommendation), `rejected`, or `resolved` (no choice was offered).
  static Map<String, Object?> selectionOf(
    Map<String, Object?> d,
    List<Map> options,
  ) {
    if (unresolvedDecisionStates.contains(d['state'])) {
      return {'state': 'open'};
    }
    final history = [
      for (final h in (d['history'] as List?) ?? const []) (h as Map),
    ];
    final chosen = history.lastWhere(
      (h) => (h['owner_action'] as Map?)?['outcome'] == 'choose',
      orElse: () => const {},
    );
    if (chosen.isNotEmpty) {
      final a = chosen['owner_action'] as Map;
      return {
        'state': 'selected',
        'option_id': a['option'],
        'option_label': a['option_label'],
        'decision_version': a['decision_version'],
        'at': chosen['at'],
        'by': chosen['by'],
        'identity': a['identity'],
        'request_id': a['request_id'],
      };
    }
    final resolution = history.lastWhere(
      (h) => h['owner_action'] != null || h['user_request'] != null,
      orElse: () => const {},
    );
    final outcome = (resolution['owner_action'] as Map?)?['outcome'];
    if (outcome == 'reject') return {'state': 'rejected', 'at': resolution['at']};
    if (options.length >= 2 && resolution.isNotEmpty) {
      return {
        'state': 'selection_pending',
        'at': resolution['at'],
        'by': resolution['by'],
        'recorded_outcome': outcome ?? 'resolved_without_owner_action',
        'recorded_words': resolution['user_request'],
        'note':
            'The approval is recorded and kept, but it did not name which of '
            'the offered options it selected. Only that selection is missing.',
      };
    }
    return {'state': 'resolved'};
  }

  /// A prose-derived option is a short choice, not a paragraph or a clause
  /// split out of one.
  static const maxProseOptionLabel = 200;

  /// The alternatives a judgment states: lettered ("(A) …", "OPTION B
  /// (recommended): …") or "choose whether to X, or Y". Empty when it
  /// states one proposal (approve or reject it).
  static List<Map<String, Object?>> parseOptions(String op) {
    String tidy(String s) {
      var t = s.trim().replaceAll(RegExp(r'[\s;,.]*(\bor)?[\s;,.]*$'), '');
      t = t.replaceFirst(
        RegExp(r'^recommended[\s:,)]*', caseSensitive: false),
        '',
      );
      return t.isEmpty ? t : '${t[0].toUpperCase()}${t.substring(1)}';
    }

    final marker = RegExp(
      r'\(([A-E])(,\s*recommended)?\)\s*|\bOPTION\s+([A-E])\b\s*(\(recommended\))?\s*:?\s*',
      caseSensitive: false,
    );
    final ms = marker.allMatches(op).toList();
    final letters = {for (final m in ms) (m[1] ?? m[3])!.toUpperCase()};
    if (ms.length >= 2 && letters.length == ms.length) {
      return [
        for (var i = 0; i < ms.length; i++)
          {
            'id': (ms[i][1] ?? ms[i][3])!.toUpperCase(),
            'label': tidy(
              op.substring(
                ms[i].end,
                i + 1 < ms.length ? ms[i + 1].start : op.length,
              ),
            ),
            'recommended':
                ms[i][2] != null ||
                ms[i][4] != null ||
                op.substring(ms[i].end).toLowerCase().startsWith('recommended'),
          },
      ];
    }
    final whether = RegExp(
      r'\b(?:choose|decide)\s+whether\s+to\s+',
      caseSensitive: false,
    ).firstMatch(op);
    if (whether == null) return const [];
    final rest = op.substring(whether.end);
    final or = RegExp(
      r'(?:;|,)\s+or\s+|\.\s+Alternatively,?\s+',
      caseSensitive: false,
    ).firstMatch(rest);
    if (or == null) return const [];
    final second = rest.substring(or.end);
    final stop = RegExp(r'\.(\s|$)').firstMatch(second);
    // "…, or …" in running prose is not two choices unless both are short
    // and complete. Otherwise the decision is one proposal (or needs a
    // structured decision_summary), never a paragraph and a fragment.
    final firstLabel = tidy(rest.substring(0, or.start)),
        secondLabel = tidy(
          stop == null ? second : second.substring(0, stop.start),
        );
    if (firstLabel.length > maxProseOptionLabel ||
        secondLabel.length > maxProseOptionLabel ||
        firstLabel.contains(': ') ||
        secondLabel.split(RegExp(r'\s+')).length < 3) {
      return const [];
    }
    return [
      {
        'id': '1',
        'label': tidy(rest.substring(0, or.start)),
        'recommended': false,
      },
      {
        'id': '2',
        'label': tidy(stop == null ? second : second.substring(0, stop.start)),
        'recommended': false,
      },
    ];
  }

  /// Changes whenever the decision's history or its authorization does:
  /// an action names the version it was offered.
  /// The version an owner action is checked against. It extends the stored
  /// [stored] version with what is actually offered (title, options and
  /// each action's outcome, option, label and exact confirmation), so a
  /// decision whose choices were amended after it was shown is stale:
  /// an action offered earlier is refused, never mapped onto a new choice.
  static String offerVersion(
    String stored,
    String title,
    List<Map> options,
    List<Map> actions,
  ) => sha256
      .convert(
        utf8.encode(
          jsonEncode([
            stored,
            title,
            [
              for (final o in options) [o['id'], o['label']],
            ],
            [
              for (final a in actions)
                [a['outcome'], a['option'], a['label'], a['confirmation']],
            ],
          ]),
        ),
      )
      .toString()
      .substring(0, 16);

  static String versionOf(Map<String, Object?> d, Map<String, Object?>? grant) {
    final history = (d['history'] as List?) ?? const [];
    final last = history.lastOrNull as Map?;
    return sha256
        .convert(
          utf8.encode(
            jsonEncode([
              history.length,
              last?['at'],
              last?['state'],
              grant?['id'],
              grant?['state'],
            ]),
          ),
        )
        .toString()
        .substring(0, 16);
  }

  Map<String, Object?>? _grant(Map<String, Object?> d) =>
      decisions.authorizations.forDecision('${d['project']}', '${d['id']}');

  static String _stateLabel(String state, bool deferred) => switch (state) {
    'pending' => deferred ? 'Deferred (still pending)' : 'Needs your decision',
    'authorized' => 'Authorized; its plan has not completed',
    'executing' => 'Authorized; its plan is running',
    'failed' => 'Authorized; its plan run failed',
    'completed' => 'Decided',
    'decided_by_user' => 'Decided by the owner',
    'authorized_by_owner' => 'Approved (authorized, not yet verified as done)',
    'declined_by_owner' => 'Rejected by the owner',
    'closed_by_owner' => 'Closed by the owner (no longer needed)',
    'covered_by_standing_authorization' =>
      'Covered by the standing routine authorization',
    'superseded' => 'Superseded by a newer review',
    'cancelled' => 'Withdrawn',
    _ => state,
  };

  static Map<String, String> _consequences(String cat, bool planned) =>
      switch (cat) {
        'protected_operation' => {
          'approve': planned
              ? 'Not available here: an authorized plan carries this out, and '
                    'it is resolved when the Bridge verifies that plan\'s run.'
              : 'Permits exactly the stated operation, within its limits, '
                    'bound to your identity. It is recorded as authorized, not '
                    'done: the Bridge still checks every launch against it.',
          'reject':
              'The operation stays unauthorized and the decision closes; '
              'engineering that does not depend on it continues.',
          'defer':
              'Nothing changes: it stays pending, authorizes nothing, and '
              'blocks only the work that depends on it.',
          'close': _closeConsequence,
        },
        _ => {
          'approve':
              'Records the technical direction you chose; later cycles follow '
              'it. Any protected operation it implies (production '
              'deployment, database or source changes) still needs its own '
              'approval.',
          'reject':
              'Records that the proposal is rejected; engineering continues '
              'on work that does not depend on it.',
          'defer':
              'Nothing changes: it stays pending and blocks only the work '
              'that depends on it.',
          'close': _closeConsequence,
        },
      };

  static const _closeConsequence =
      'Moves it to history as closed by you, with the record kept. It '
      'authorizes nothing and starts nothing.';

  List<Map<String, Object?>> _actions(
    Map<String, Object?> d,
    String cat,
    List<Map> options,
    String title,
    String op,
    bool planned,
  ) {
    const judgmentOnly =
        'This records a technical direction only: it authorizes no protected '
        'operation (production deployment, database changes, authoritative '
        'source facts); each still needs its own approval.';
    Map<String, Object?> a(
      String outcome,
      String label,
      String confirm, {
      String? option,
    }) => {
      'outcome': outcome,
      'option': ?option,
      'label': label,
      'confirmation': confirm,
    };
    // "No longer needed": retires an open decision without approving or
    // rejecting what it asked. Never offered while an authorized plan is
    // carrying the decision out (that plan's verified run resolves it).
    final close = planned
        ? null
        : a(
            'close',
            'No longer needed',
            'Close "$title" as no longer needed. It moves to history as '
                'closed by the owner and the record is kept. Nothing is '
                'authorized and nothing is started.',
          );
    final defer = a(
      'defer',
      'Defer',
      'Defer "$title". It stays pending, authorizes nothing, and keeps '
          'blocking only the work that depends on it.',
    );
    return switch (cat) {
      'protected_operation' => [
        if (!planned)
          a(
            'approve',
            'Approve',
            'Authorize exactly this operation, within its stated limits: '
                '$op Nothing beyond it is authorized, and it counts as done '
                'only when the Bridge verifies the work.',
          ),
        a(
          'reject',
          'Reject',
          'Reject "$title". The operation stays unauthorized; work that does '
              'not depend on it continues.',
        ),
        ?close,
        defer,
      ],
      _ when options.length >= 2 => [
        for (final o in options)
          a(
            'choose',
            'Choose ${o['id']}',
            'Record your decision on "$title": option ${o['id']}, '
                '${o['label']}. $judgmentOnly',
            option: '${o['id']}',
          ),
        ?close,
        defer,
      ],
      _ => [
        a('approve', 'Approve', 'Approve "$title". $judgmentOnly'),
        a(
          'reject',
          'Reject',
          'Reject "$title". Nothing is authorized; work that does not depend '
              'on it continues.',
        ),
        ?close,
        defer,
      ],
    };
  }

  /// The review that raised [d] (its note is the full rationale).
  Map<String, Object?>? _review(Map<String, Object?> d) {
    final e = decisions.manager.get('${d['execution_id']}');
    if (e == null) return null;
    final record = decisions.recordOf(e);
    final reviews = [
      record?['review'],
      ...((record?['review_history'] as List?) ?? const []),
    ];
    return reviews
        .whereType<Map>()
        .where((r) => r['at'] == d['review_at'])
        .firstOrNull
        ?.cast<String, Object?>();
  }

  /// Whether the owner was told: the event run's Work-chat report names
  /// this decision (record_owner_report). The Bridge observes that record,
  /// not a push notification on the owner's devices.
  Map<String, Object?> _notification(Map<String, Object?> d) {
    final e = decisions.manager.get('${d['execution_id']}');
    final report = e == null
        ? null
        : decisions.recordOf(e)?['owner_report'] as Map?;
    if (report != null && report['decision_id'] == d['id']) {
      return {
        'state': 'reported_in_work_chat',
        'at': report['recorded_at'],
        'session': report['openai_session'],
      };
    }
    return {
      'state': 'not_reported',
      'note':
          'No Work-chat report names it yet; it is listed here and in every '
          'get_pending_handoff until resolved.',
    };
  }

  // -------------------------------------------------------------- actions

  /// Records the owner's [outcome] (approve, choose with [option], reject
  /// or defer) on decision [id], offered at [expectedVersion]. [caller] is
  /// the authenticated identity the surface established (never a name
  /// from text); [source] is `monitor` or `chatgpt`. [confirmation], when
  /// given, must be the exact confirmation text the action was offered
  /// with. Throws [DecisionConflict] (stale or already handled),
  /// [StateError] (not permitted) or [ArgumentError] (not offered).
  Map<String, Object?> submit(
    String projectId,
    String id, {
    required String outcome,
    String? option,
    required String expectedVersion,
    required String userRequest,
    required Map<String, Object?> caller,
    required String source,
    String? requestId,
    String? comment,
    String? confirmation,
  }) {
    final who = OwnerAuthorizations.identity(caller);
    final current = get(projectId, id);
    if (current == null) {
      throw ArgumentError('Unknown decision "$id" for $projectId.');
    }
    if (requestId != null && _recorded(current, requestId)) {
      return {'decision': current, 'unchanged': true};
    }
    if (outcome == 'choose' &&
        (current['selection'] as Map?)?['state'] == 'selected' &&
        (current['selection'] as Map)['option_id'] == option) {
      return {'decision': current, 'unchanged': true};
    }
    final completesSelection =
        current['selection_pending'] == true && outcome == 'choose';
    if (current['open'] != true && !completesSelection) {
      throw DecisionConflict(
        '$id was already handled: ${current['state_label']}. Nothing was changed.',
        current,
      );
    }
    if (current['version'] != expectedVersion) {
      throw DecisionConflict(
        '$id changed since it was shown (now: ${current['state_label']}). '
        'Nothing was recorded; review it again.',
        current,
      );
    }
    final action = (current['actions'] as List)
        .cast<Map>()
        .where(
          (a) =>
              a['outcome'] == outcome &&
              (a['option'] == null || a['option'] == option),
        )
        .firstOrNull;
    if (action == null) {
      throw ArgumentError(
        '"$outcome${option == null ? '' : ' $option'}" is not offered for $id; '
        'offered: ${(current['actions'] as List).map((a) => '${(a as Map)['outcome']}${a['option'] == null ? '' : ' ${a['option']}'}').join(', ')}.',
      );
    }
    if (confirmation != null && confirmation != action['confirmation']) {
      throw DecisionConflict(
        'The confirmation does not match what $id now asks; nothing was recorded.',
        current,
      );
    }
    final protectedApproval =
        current['category'] == 'protected_operation' && outcome == 'approve';
    if (protectedApproval &&
        authorizationsLocalOnly &&
        !(who['channel'] == 'local_cli' ||
            (who['channel'] == 'monitor' && who['access'] == 'local'))) {
      throw StateError(
        'Owner authorizations are configured to work only on the Mac; '
        'approve it on the local dashboard. Nothing was recorded.',
      );
    }
    final by = source == 'monitor'
        ? 'the owner in the Bridge Monitor (${who['access']})'
        : source == 'local_cli'
        ? 'the owner on the Mac (./bridge decisions close)'
        : 'ChatGPT (submit_owner_decision, the owner\'s words)';
    final words = redact(userRequest.trim());
    final note = comment == null || comment.trim().isEmpty
        ? null
        : redact(
            comment.trim().length > 1000
                ? comment.trim().substring(0, 1000)
                : comment.trim(),
          );
    final optionLabel = (current['options'] as List)
        .cast<Map>()
        .where((o) => o['id'] == option)
        .firstOrNull?['label'];
    final now = DateTime.now().toUtc().toIso8601String();
    final ownerAction = {
      'outcome': outcome,
      'option': ?option,
      'option_label': ?optionLabel,
      'decision_version': expectedVersion,
      if (completesSelection) 'completes_selection_recorded_at': (current['selection'] as Map)['at'],
      'scope': action['confirmation'],
      'source': source,
      'identity': who,
      'request_id': ?requestId,
      'comment': ?note,
      'at': now,
    };
    // The race check inside the store compares stored state only; the offered
    // choices were already checked against [expectedVersion] above.
    final storedVersion = versionOf(
      decisions.forProject(projectId).firstWhere((x) => x['id'] == id),
      _grant(decisions.forProject(projectId).firstWhere((x) => x['id'] == id)),
    );
    try {
      _apply(
        projectId,
        id,
        current,
        action,
        outcome,
        option,
        optionLabel,
        storedVersion,
        caller,
        by,
        words,
        now,
        ownerAction,
      );
    } on _Changed {
      final now = get(projectId, id)!;
      throw DecisionConflict(
        '$id was changed elsewhere at the same moment (now: '
        '${now['state_label']}). Nothing was recorded; review it again.',
        now,
      );
    }
    log(
      'Owner decision $id: $outcome${option == null ? '' : ' $option'} by $by.',
    );
    _changes.add(id);
    return {'decision': get(projectId, id), 'unchanged': false};
  }

  void _apply(
    String projectId,
    String id,
    Map<String, Object?> current,
    Map action,
    String outcome,
    String? option,
    Object? optionLabel,
    String expectedVersion,
    Map<String, Object?> caller,
    String by,
    String words,
    String now,
    Map<String, Object?> ownerAction,
  ) {
    decisions.change(projectId, id, (s) {
      if (versionOf(s, decisions.authorizations.forDecision(projectId, id)) !=
          expectedVersion) {
        throw const _Changed();
      }
      final history = s['history'] as List;
      String state;
      Map<String, Object?> extra = const {};
      switch ((current['category'], outcome)) {
        case (_, 'defer'):
          state = '${s['state']}';
          extra = {'deferred': true};
        case ('protected_operation', 'approve'):
          final grant = decisions.authorizations.grant(
            projectId,
            operations: {
              for (final b in (s['blocks'] as List?) ?? const []) '$b',
            },
            scope: 'Exactly decision $id: ${s['operation']}',
            userRequest: words.length >= 10
                ? words
                : 'Approved: ${action['confirmation']}',
            caller: caller,
            by: by,
            decisionId: id,
            decisionOperation: '${s['operation']}',
          );
          // The stored decision stays as it is: its authorized state is
          // derived from the grant (revoking it reopens the decision). The
          // entry records what this action produced.
          state = 'authorized_by_owner';
          // The stored record mirrors the grant (state and reason only), so a
          // reader of the store stops reporting it as pending; the grant stays
          // the authority and revoking it reopens the decision.
          s['state'] = 'authorized_by_owner';
          s['state_reason'] =
              'Authorized by the owner (authorization ${grant['id']}). The operation is permitted; it is not recorded as done.';
          extra = {'authorization': grant['id']};
        case ('protected_operation', 'reject'):
          state = s['state'] = 'declined_by_owner';
        case (_, 'close'):
          state = s['state'] = 'closed_by_owner';
          s['state_reason'] = 'Closed by the owner as no longer needed.';
          extra = {
            'decision': 'Closed by the owner: no longer needed',
            if (ownerAction['comment'] != null) 'reason': ownerAction['comment'],
          };
        default:
          state = s['state'] = 'decided_by_user';
          extra = {
            'decision': switch (outcome) {
              'choose' => 'Option $option: $optionLabel',
              'approve' => 'Approved: ${s['operation']}',
              _ => 'Rejected: ${s['operation']}',
            },
          };
      }
      history.add({
        'at': now,
        'state': state,
        'by': by,
        'user_request': words,
        ...extra,
        'owner_action': ownerAction,
      });
    });
  }

  static bool _recorded(Map<String, Object?> d, String requestId) =>
      ((d['history'] as List?) ?? const []).any(
        (h) => ((h as Map)['owner_action'] as Map?)?['request_id'] == requestId,
      );
}

/// Raised inside the decision lock when the record changed after it was
/// shown; [OwnerDecisionCenter.submit] turns it into a [DecisionConflict].
class _Changed implements Exception {
  const _Changed();
}
