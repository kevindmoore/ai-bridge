import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/bridge_api.dart';
import '../data/models.dart';
import '../state/monitor_controller.dart';
import 'common.dart';
import '../state/presentation.dart';
import '../data/navigation.dart';
import 'details.dart';
import 'waiting_for_chatgpt.dart';
import 'overview.dart';
import '../state/overview_model.dart';

import 'dart:async';

/// Identifiers that never belong in the default view of a decision: hashes,
/// execution, decision and authorization ids, process ids, file paths and URLs.
final _technicalText = RegExp(
  r'[0-9a-f]{12,}|\bexec_\d|\bdec-exec|\bauth-[a-z0-9]|/Users/|~/|'
  r'\.(dart|json|jsonl|md|py)\b|\bPIDs?\s?\d|\bpid\s?\d|https?://|\bsha256\b',
  caseSensitive: false,
);

/// [value] for the default (non-technical) view of a decision: at most
/// [sentences] whole sentences, or empty when it contains identifiers or is
/// still too long. Callers then show a plain fallback; the complete text stays
/// under Technical details.
String plainText(String value, {int sentences = 2}) {
  final trimmed = value.trim();
  if (trimmed.isEmpty || _technicalText.hasMatch(trimmed)) return '';
  final shown = sentencesOf(trimmed).take(sentences).join(' ');
  return shown.length > 280 ? '' : shown;
}

class DecisionPage extends StatefulWidget {
  const DecisionPage({super.key, required this.c, required this.decision});
  final MonitorController c;
  final OwnerDecision decision;
  @override
  State<DecisionPage> createState() => _DecisionPageState();
}

class _DecisionPageState extends State<DecisionPage> {
  /// The Bridge's answer to the last recorded action, shown until the owner leaves.
  Json? recorded;
  String recordedLabel = '';

  /// One request id per (decision, option, version): every retry of the same choice repeats it, so the
  /// Bridge records the choice at most once however many attempts or lost acknowledgments there are.
  final _requestIds = <String, String>{};

  /// The saved result, scrolled into view once it replaces the action.
  final _resultKey = GlobalKey();

  /// Click, send, response and render times of the last choice made on this page (client side; the server's
  /// own commit timings arrive in the response).
  Json timings = const {};
  @override
  void initState() {
    super.initState();
    // The page may have been opened from an older snapshot; read the current state.
    unawaited(widget.c.refresh());
  }

  /// The live decision (by id), so choices amended after this page opened replace the snapshot.
  OwnerDecision live() =>
      [
        ...widget.c.decisions.value,
        ...widget.c.closedDecisions.value,
      ].where((x) => x.id == widget.decision.id).firstOrNull ??
      widget.decision;

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Owner decision')),
    body: SelectionArea(
      child: SignalBuilder(builder: (context) => _body(context, live())),
    ),
  );

  Widget _body(BuildContext context, OwnerDecision d) {
    final c = widget.c;
    final actions = d.isOpen ? d.actions : const <Json>[];
    final recommended = actions
        .where(
          (a) =>
              d.recommendedOption.isNotEmpty &&
              a['option'] == d.recommendedOption,
        )
        .firstOrNull;
    // Recommended first, "decide later" last.
    final ordered = [
      ...actions.where((a) => a['outcome'] != 'defer' && a != recommended),
      ...actions.where((a) => a['outcome'] == 'defer'),
    ];
    if (recommended != null) ordered.insert(0, recommended);
    final registered = registration(c.automation.value, d);
    // Older servers sent no summary at all: present those like a legacy record.
    final legacy = d.summary['legacy_fallback'] == true || d.summary.isEmpty;
    final issues = d.separateIssues;
    return pageBody('decision-${d.id}', [
      metadata('Project', text(d.raw['project_name'], d.project)),
      Text(
        plainText(d.title, sentences: 1).isEmpty
            ? 'Owner decision required'
            : plainText(d.title, sentences: 1),
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 8,
        children: [
          StatusChip(
            d.isOpen
                ? 'Needs your decision'
                : text(d.raw['state_label'], 'Decided'),
            d.isOpen ? Tone.warn : Tone.good,
          ),
        ],
      ),
      const SizedBox(height: 16),
      if (d.isOpen && d.outOfDateNote.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 12),
          child: Container(
            key: const Key('out-of-date-note'),
            width: double.infinity,
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: toneColor(Tone.warn).withValues(alpha: .08),
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: toneColor(Tone.warn).withValues(alpha: .45)),
            ),
            child: Text(
              'May be out of date. ${d.outOfDateNote}',
              style: const TextStyle(height: 1.5),
            ),
          ),
        ),
      if (recorded != null) KeyedSubtree(key: _resultKey, child: _success(d)),
      if (d.isSelectionPending) _selectionPending(d),
      if (!d.isOpen) _recorded(d),
      // Default view: one or two plain sentences. Evidence, limits, the
      // reviewer's wording and every identifier are under Technical details.
      card(
        Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            paragraph(
              plainText(d.explanation).isEmpty
                  ? 'The reviewer has asked for your decision. The full request is under Technical details.'
                  : plainText(d.explanation),
            ),
            if (legacy)
              paragraph(
                'This older decision has no short summary. Its complete wording is under Technical details.',
              ),
          ],
        ),
      ),
      if (d.isOpen && actions.isNotEmpty)
        card(
          Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              cardTitle('Your choice'),
              if (d.recommendation.isNotEmpty && recommended != null) ...[
                Text.rich(
                  TextSpan(
                    children: [
                      const TextSpan(
                        text: 'Recommended: ',
                        style: TextStyle(color: Color(0xffa7b5c0)),
                      ),
                      TextSpan(
                        text: text(
                          recommended['title'],
                          actionLabel(recommended),
                        ),
                        style: const TextStyle(fontWeight: FontWeight.w700),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
              ],
              if (error().isNotEmpty) paragraph(error()),
              SignalBuilder(
                builder: (context) => c.unreconciled.value.isEmpty
                    ? const SizedBox.shrink()
                    : paragraph(
                        'The result of your last action is unconfirmed. The saved state is being re-read. Nothing is resent automatically; check this decision before acting again.',
                      ),
              ),
              for (final a in ordered) _option(context, d, a, a == recommended),
              paragraph(d.authorization),
            ],
          ),
        ),
      if (d.isOpen && actions.isEmpty)
        paragraph(
          'This decision must be handled through its existing authoritative review process.',
        ),
      if (d.isOpen)
        SignalBuilder(
          builder: (context) => c.canDecide && c.connected.value
              ? const SizedBox.shrink()
              : Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    paragraph(
                      c.notice.value.isNotEmpty ? c.notice.value : 'This session has no verified owner-decision capability. Sign in as owner before choosing an action.',
                    ),
                    if (c.overview.value?.readOnly == true)
                      TextButton(
                        onPressed: () =>
                            openBrowserLink('/monitor/login', sameTab: true),
                        child: const Text('Sign in as owner'),
                      ),
                  ],
                ),
        ),
      if (d.references.any((r) => text(r['kind']) == 'execution'))
        for (final r in d.references.where(
          (r) => text(r['kind']) == 'execution',
        ))
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: () =>
                  openExecution(context, c, d.project, text(r['id'])),
              child: Text(
                '${text(r['label'], 'Execution')}: open the complete evidence',
              ),
            ),
          ),
      ExpansionTile(
        key: PageStorageKey('technical-${d.id}'),
        title: const Text('Technical details'),
        maintainState: true,
        children: [
          ..._background(d, legacy, registered, issues),
          metadata('Execution', text(d.raw['execution_id'])),
          metadata('Decision', d.id),
          metadata('Decision version', d.version),
          metadata('Requested at', text(d.raw['requested_at'])),
          if (timings.isNotEmpty)
            section('Timings of your last choice', [
              paragraph(const JsonEncoder.withIndent('  ').convert(timings)),
            ]),
          for (final r in d.references.where(
            (r) => text(r['kind']) != 'execution',
          ))
            metadata(
              text(r['label'], text(r['kind'], 'Record')),
              text(r['id']),
            ),
          if (issues.isNotEmpty && registeredAssignment(c.automation.value, d))
            section(
              registeredAssignment(c.automation.value, d)
                  ? 'Earlier issue (history; the assignment is now registered)'
                  : 'Separate issue, not part of this choice',
              [
                for (final i in issues)
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (text(i['title']).isNotEmpty)
                        Text(
                          text(i['title']),
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      paragraph(text(i['text'])),
                    ],
                  ),
              ],
            ),
          if (d.retainedOperation.isNotEmpty && !legacy)
            section('The reviewer\'s wording, as recorded', [
              for (final sentence in sentencesOf(d.retainedOperation))
                paragraph(sentence),
            ]),
          section('Original operation', [paragraph(text(d.raw['operation']))]),
          section('Raw review text', [paragraph(d.why)]),
          section('Recorded evidence and history', [
            paragraph(
              const JsonEncoder.withIndent('  ')
                  .convert(d.raw['technical_details'] ?? d.raw),
            ),
          ]),
          section('Exact action confirmations', [
            for (final a in d.actions) paragraph(text(a['confirmation'])),
          ]),
          if (text(d.raw['execution_id']).isNotEmpty)
            TextButton(
              onPressed: () => openExecution(
                context,
                c,
                d.project,
                text(d.raw['execution_id']),
              ),
              child: const Text('Open complete execution evidence'),
            ),
        ],
      ),
    ]);
  }

  String error() => '';

  /// Everything behind the short summary, shown only in Technical details: the
  /// reviewer's full explanation, limits, evidence and recommendation, where
  /// things stand, separate issues, and what each choice authorizes in full.
  List<Widget> _background(
    OwnerDecision d,
    bool legacy,
    String registered,
    List<Json> issues,
  ) {
    Widget heading(String title) => Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 6),
      child: Text(
        title,
        style: const TextStyle(
          fontWeight: FontWeight.w700,
          color: Color(0xffa7b5c0),
        ),
      ),
    );
    return [
      heading('What happened'),
      paragraph(d.explanation),
      if (d.limitations.isNotEmpty) ...[
        heading(legacy ? 'Limits of this summary' : 'Key limitation'),
        for (final l in d.limitations) paragraph(l),
      ],
      if (legacy && d.retainedOperation.isNotEmpty) ...[
        heading('The reviewer\'s wording, as recorded'),
        for (final sentence in sentencesOf(d.retainedOperation))
          paragraph(sentence),
      ],
      if (d.evidence.isNotEmpty) ...[
        heading('What the evidence shows'),
        for (final sentence in d.evidence) _bullet(sentence),
      ],
      if (d.recommendation.isNotEmpty) ...[
        heading('The reviewer\'s recommendation'),
        paragraph(d.recommendation),
        paragraph(
          'This is the reviewer’s opinion, not a verified fact. The choice is yours.',
        ),
      ],
      if (text(d.recordedOutcome['owner_request']).isNotEmpty) ...[
        heading('Your recorded confirmation'),
        paragraph(text(d.recordedOutcome['owner_request'])),
      ],
      if (text(d.recordedOutcome['chosen']).isNotEmpty) ...[
        heading('Your recorded choice'),
        paragraph(text(d.recordedOutcome['chosen'])),
      ],
      if (text(d.selection['option_id']).isNotEmpty) ...[
        heading('Recorded selection'),
        paragraph(recordedSelection(d.selection)),
      ],
      // Only when the default card could not show it in plain words.
      if (text(d.recordedOutcome['by']).isNotEmpty &&
          plainText(text(d.recordedOutcome['by']), sentences: 1).isEmpty) ...[
        heading('Recorded by'),
        paragraph(text(d.recordedOutcome['by'])),
      ],
      heading('Where things stand'),
      paragraph(registered),
      if (d.blocked.isNotEmpty) paragraph(d.blocked),
      if (d.mayContinue.isNotEmpty) paragraph(d.mayContinue),
      if (issues.isNotEmpty &&
          !registeredAssignment(widget.c.automation.value, d)) ...[
        heading('Separate issues, not part of this choice'),
        for (final i in issues) ...[
          if (text(i['title']).isNotEmpty)
            Text(
              text(i['title']),
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          paragraph(text(i['text'])),
        ],
      ],
      if (d.actions.any((a) => text(a['authorizes']).isNotEmpty)) ...[
        heading('What each choice authorizes'),
        for (final a in d.actions)
          if (text(a['authorizes']).isNotEmpty)
            paragraph(
              '${text(a['title'], actionLabel(a))}: ${text(a['authorizes'])}',
            ),
      ],
    ];
  }

  Widget _bullet(String sentence) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(width: 18, child: Text('•')),
        Expanded(child: Text(sentence, style: const TextStyle(height: 1.55))),
      ],
    ),
  );

  /// One choice: a short label on the button; what it records and authorizes beside it, never in it.
  Widget _option(
    BuildContext context,
    OwnerDecision d,
    Json a,
    bool recommended,
  ) {
    final c = widget.c;
    final title = text(a['title'], actionLabel(a));
    return Container(
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: recommended
              ? toneColor(Tone.info).withValues(alpha: .6)
              : const Color(0xff34414b),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 10,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                title,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (recommended)
                const StatusChip(
                  'Recommended',
                  Tone.info,
                  icon: Icons.thumb_up_alt_outlined,
                ),
            ],
          ),
          const SizedBox(height: 6),
          if (plainText(text(a['description'])).isNotEmpty)
            paragraph(plainText(text(a['description']))),
          // A short consequence only; the full scope it authorizes is under
          // Technical details and on the confirmation page.
          if (plainText(d.consequenceFor(a), sentences: 1).isNotEmpty)
            paragraph(plainText(d.consequenceFor(a), sentences: 1)),
          if (text(a['unavailable_reason']).isNotEmpty)
            paragraph(text(a['unavailable_reason'])),
          Align(
            alignment: Alignment.centerLeft,
            child: SignalBuilder(
              builder: (context) => FilledButton(
                onPressed:
                    c.busy.value ||
                        c.unreconciled.value.isNotEmpty ||
                        a['available'] == false ||
                        !c.canDecide ||
                        !c.connected.value
                    ? null
                    : () => _choose(context, d, a),
                child: Text(actionLabel(a)),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// Button → confirmation page (the exact confirmation text) → HTTP mutation → durable decision → refreshed page.
  Future<void> _choose(
    BuildContext context,
    OwnerDecision shown,
    Json a,
  ) async {
    final c = widget.c;
    final label = text(a['title'], actionLabel(a));
    final key = '${shown.id}|${a['outcome']}|${a['option']}|${shown.version}';
    final requestId = _requestIds.putIfAbsent(
      key,
      () => 'flutter-${DateTime.now().microsecondsSinceEpoch}',
    );
    final clicked = Stopwatch();
    final step = ValueNotifier('');
    // "No longer needed" takes an optional one-line reason.
    final note = a['outcome'] == 'close' ? TextEditingController() : null;
    final decisionPath =
        'approvals/${Uri.encodeComponent(shown.project)}/${Uri.encodeComponent(shown.id)}';
    // The decision as saved now, or a failure saying nothing was submitted.
    Future<OwnerDecision> readSaved() async {
      try {
        return OwnerDecision(await c.api.get(decisionPath));
      } on BridgeFailure catch (e) {
        throw BridgeFailure(
          '${e.message}\n\nThe Monitor checks the decision before sending your choice, and that check failed, so your choice was not sent. Press the button again when ready: it repeats the same request and cannot record your choice twice.',
          details: e.details.isEmpty ? e.message : e.details,
          retryable: true,
          submission: Submission.notSubmitted,
        );
      }
    }

    Json recovered(OwnerDecision fresh) {
      unawaited(c.refresh());
      return {
        'decision': fresh.raw,
        'unchanged': true,
        'durable': true,
        'after': fresh.raw['after'],
        '_recovered': true,
        '_client_timings': {'check_ms': clicked.elapsedMilliseconds},
      };
    }

    final result = await confirmAction(
      context,
      c,
      title: 'Confirm: ${actionLabel(a)}',
      busyLabel: 'Saving decision…',
      progress: step,
      // Plain words by default; what is recorded is still the exact
      // confirmation below, unchanged, never this shorter text.
      explanation: [
        plainText(label, sentences: 1).isEmpty
            ? actionLabel(a)
            : plainText(label, sentences: 1),
        if (plainText(shown.consequenceFor(a), sentences: 1).isNotEmpty)
          plainText(shown.consequenceFor(a), sentences: 1),
        'Your choice applies to the exact request under Technical details, and only to it.',
      ].join('\n\n'),
      details:
          'Exact confirmation recorded with your choice:\n${text(a['confirmation'])}'
          '${shown.consequenceFor(a).isEmpty ? '' : '\n\nRecords: ${shown.consequenceFor(a)}'}'
          '${text(a['authorizes']).isEmpty ? '' : '\n\nAuthorizes: ${text(a['authorizes'])}'}'
          '\n\nDecision ${shown.id}, version ${shown.version}.',
      button: actionLabel(a),
      note: note,
      action: () async {
        clicked
          ..reset()
          ..start();
        // Read the decision as it is now. A view older than the choices offered is never submitted.
        step.value = 'Checking the decision…';
        final fresh = await readSaved();
        // A lost acknowledgment: the first attempt committed. Report that, never an error or a second request.
        if (fresh.committedBy(requestId)) return recovered(fresh);
        if (!fresh.isOpen) {
          unawaited(c.refresh());
          throw BridgeFailure(
            'This decision was already handled (${text(fresh.raw['state_label'], 'no longer pending')}), so your choice was not sent.',
            submission: Submission.notSubmitted,
          );
        }
        if (fresh.fingerprint != shown.fingerprint) {
          unawaited(c.refresh());
          throw BridgeFailure(
            decisionErrorMessage('changed since it was shown'),
            submission: Submission.notSubmitted,
          );
        }
        final sendMs = clicked.elapsedMilliseconds;
        step.value = 'Submitting your decision…';
        try {
          final r = await c.mutate(
            decisionPath,
            {
              'expected_version': shown.version,
              'outcome': a['outcome'],
              'option': a['option'],
              'confirmation': a['confirmation'],
              'request_id': requestId,
              if (note != null && note.text.trim().isNotEmpty)
                'comment': note.text.trim(),
            },
            'decision',
            localOnly: false,
            onRecorded: () => step.value = 'Saved. Updating the page…',
          );
          return {
            ...r,
            '_client_timings': {
              'check_ms': sendMs,
              'round_trip_ms': clicked.elapsedMilliseconds - sendMs,
            },
          };
        } on BridgeFailure catch (e) {
          if (e.submission == Submission.notSubmitted) rethrow;
          if (!e.uncertain) {
            throw BridgeFailure(
              decisionErrorMessage(e.message),
              details: e.details,
              retryable: e.retryable,
            );
          }
          // The answer was lost: the saved state decides, before any retry.
          step.value = 'Confirming whether it was saved…';
          await c.reconcile();
          final OwnerDecision after;
          try {
            after = OwnerDecision(await c.api.get(decisionPath));
          } on BridgeFailure catch (read) {
            throw BridgeFailure(
              'The Bridge did not confirm your choice and its saved state cannot be read yet, so it may or may not have been saved. Nothing will be resent automatically. When the Monitor reconnects, press the button again: it checks first and can never record your choice twice.',
              uncertain: true,
              details: [
                e.details,
                read.details,
              ].where((d) => d.isNotEmpty).join('; '),
            );
          }
          if (after.committedBy(requestId)) return recovered(after);
          throw BridgeFailure(
            'The Bridge\'s saved state shows no record of this request, so your choice is not saved. You can press the button again: it repeats the same request, and if the earlier attempt still arrives the Bridge records your choice only once.',
            details: e.details,
            retryable: true,
          );
        }
      },
    );
    if (result != null && mounted) {
      final received = clicked.elapsedMilliseconds;
      setState(() {
        recorded = result;
        recordedLabel = label;
        timings = {
          ...object(result['_client_timings']),
          'click_to_response_ms': received,
          'server': object(result['timings']),
        };
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        final shown = _resultKey.currentContext;
        if (shown != null && shown.mounted) {
          Scrollable.ensureVisible(shown);
        }
        if (mounted) {
          setState(
            () => timings = {
              ...timings,
              'click_to_render_ms': clicked.elapsedMilliseconds,
            },
          );
        }
      });
    }
  }

  /// A visible, truthful result of a recorded action.
  Widget _success(OwnerDecision d) {
    final r = object(recorded?['decision']);
    final deferred = r['open'] == true;
    return Container(
      key: const Key('decision-result'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 16),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: toneColor(Tone.good).withValues(alpha: .08),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: toneColor(Tone.good).withValues(alpha: .5)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                Icons.check_circle_outline,
                color: toneColor(Tone.good),
                size: 18,
              ),
              const SizedBox(width: 8),
              // Wraps on a phone instead of overflowing.
              Expanded(
                child: Text(
                  deferred
                      ? 'Recorded: decide later'
                      : 'Recorded: $recordedLabel',
                  style: TextStyle(
                    fontWeight: FontWeight.w700,
                    color: toneColor(Tone.good),
                  ),
                ),
              ),
            ],
          ),
          if (deferred)
            const Padding(
              padding: EdgeInsets.only(top: 6),
              child: Text(
                'The decision stays pending and authorizes nothing.',
                style: TextStyle(height: 1.5),
              ),
            ),
          const SizedBox(height: 4),
          if (recorded?['_recovered'] == true)
            paragraph(
              'The first attempt had already been saved; its acknowledgment was lost. Nothing was recorded twice.',
            ),
          // The closed-decision card below shows the live status; this one only fills in until it can.
          if (d.after.isEmpty)
            _nextState(
              object(recorded?['after']),
              fallback: registration(widget.c.automation.value, d),
            ),
        ],
      ),
    );
  }
}

/// What actually happens after a saved decision, from the server's current assessment. It never says work
/// started unless an execution is running; a blocked or waiting state names its specific reason.
Widget _nextState(Json after, {String fallback = ''}) {
  if (after.isEmpty) {
    return fallback.isEmpty
        ? const SizedBox.shrink()
        : Text(fallback, style: const TextStyle(height: 1.5));
  }
  final state = text(after['state']);
  final tone = switch (state) {
    'running' || 'queued' => Tone.good,
    'idle' => Tone.info,
    _ => Tone.warn,
  };
  return Column(
    key: const Key('decision-next-state'),
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          const Text(
            'What happens next',
            style: TextStyle(fontWeight: FontWeight.w700),
          ),
          StatusChip(switch (state) {
            'running' => 'Running',
            'queued' => 'Queued',
            'waiting_for_owner' => 'Waiting for you',
            'idle' => 'Nothing pending',
            _ => 'Blocked',
          }, tone),
        ],
      ),
      const SizedBox(height: 6),
      paragraph(text(after['label'])),
      if (text(after['waiting_for']) == 'chatgpt')
        WaitingForChatGpt(
          since: DateTime.tryParse(text(after['waiting_since'])),
          prompt: text(after['chatgpt_prompt']),
        )
      else if (text(after['reason']).isNotEmpty)
        paragraph(text(after['reason'])),
    ],
  );
}

/// Whether the next assignment for this decision's execution is registered, from current durable state.
bool registeredAssignment(Automation? a, OwnerDecision d) {
  final p = a?.assignment;
  return p != null &&
      p.state == 'planned' &&
      p.predecessor == text(d.raw['execution_id']);
}

/// Registration and launch status from current durable state, never from an earlier failure's wording.
String registration(Automation? a, OwnerDecision d) {
  final p = a?.assignment;
  final execution = text(d.raw['execution_id']);
  if (p == null || p.predecessor != execution) {
    return 'No next assignment is registered for this result yet.';
  }
  if (p.state == 'launched') {
    return 'The next assignment was launched${p.executionId.isEmpty ? '' : ' as ${p.executionId}'}.';
  }
  final approved = object(p.raw['approval'])['state'] == 'approved';
  return 'The next assignment is registered and saved. ${approved ? 'Its approval is saved.' : 'It still needs your approval.'} It does not start until this decision is recorded. Nothing has run.';
}

/// A recorded approval that never named its option: kept exactly as recorded, with only the selection still asked for.
Widget _selectionPending(OwnerDecision d) {
  final s = d.selection;
  return Card(
    key: const Key('decision-selection-pending'),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text(
            'Your approval is recorded; which option it selected is not',
            style: TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          paragraph(
            'Recorded${text(s['at']).isEmpty ? '' : ' at ${text(s['at'])}'}${plainText(text(s['by']), sentences: 1).isEmpty ? '' : ' by ${plainText(text(s['by']), sentences: 1)}'}: the approval did not say which of the choices below you meant, and the Bridge does not assume it was the recommended one. Nothing has to be approved again. Select only the option you meant.',
          ),
        ],
      ),
    ),
  );
}

/// The selected option exactly as recorded, with its id and the decision
/// version it was recorded at; shown only under Technical details.
String recordedSelection(Json s) =>
    'Selected option: ${text(s['option_label'])} (${text(s['option_id'])})${text(s['decision_version']).isEmpty ? '' : ', decision version ${text(s['decision_version'])}'}.';

/// The closed-decision card: the outcome exactly as recorded, with its time and owner. It never asks for approval again.
Widget _recorded(OwnerDecision d) {
  final r = d.recordedOutcome;
  final label = text(
    r['label'],
    text(d.raw['state_label'], 'Decision recorded'),
  );
  final at = text(r['at']);
  // Who recorded it, the choice and the selected option in plain words; their
  // exact recorded values (identifiers, versions) are under Technical details.
  final by = plainText(text(r['by']), sentences: 1);
  final said = text(r['owner_request']);
  final chosen = text(r['chosen']);
  final option = plainText(text(d.selection['option_label']), sentences: 1);
  final selected = text(d.selection['option_id']).isNotEmpty;
  final hiddenChoice =
      option.isEmpty &&
      (selected || (chosen.isNotEmpty && plainText(chosen).isEmpty));
  return Card(
    key: const Key('decision-recorded'),
    child: Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            'Decision recorded: $label',
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
          const SizedBox(height: 8),
          if (at.isNotEmpty)
            paragraph('Recorded at $at${by.isEmpty ? '' : ' by $by'}.'),
          if (plainText(chosen).isNotEmpty)
            paragraph('Your choice: ${plainText(chosen)}'),
          if (selected && option.isNotEmpty)
            paragraph(
              'Selected option: ${option.endsWith('.') ? option : '$option.'}',
            ),
          if (hiddenChoice)
            paragraph('Your exact choice is under Technical details.'),
          // Plain words only; a recorded request with identifiers is shown
          // in full under Technical details.
          if (plainText(said).isNotEmpty) paragraph(plainText(said)),
          if (said.isNotEmpty && plainText(said).isEmpty)
            paragraph(
              'Your exact recorded confirmation is under Technical details.',
            ),
          if (d.after.isNotEmpty) ...[
            const SizedBox(height: 4),
            _nextState(d.after),
            const SizedBox(height: 8),
          ],
          paragraph(
            'This decision is closed. No further approval is requested, and the outcome above is shown exactly as it was recorded.',
          ),
        ],
      ),
    ),
  );
}

class ProposalDecisionPage extends StatefulWidget {
  const ProposalDecisionPage({
    super.key,
    required this.c,
    required this.assignment,
    required this.project,
  });
  final MonitorController c;
  final Assignment assignment;
  final String project;
  @override
  State<ProposalDecisionPage> createState() => _ProposalDecisionPageState();
}

String? journeyResult(Json result) {
  final done = (result['completed_steps'] as List? ?? const [])
          .map((x) => '$x')
          .toList(),
      remaining = text(result['remaining_step']);
  if (done.isEmpty && remaining.isEmpty) return null;
  const names = {
    'protected_operation_permission': 'protected-operation permission saved',
    'assignment_approval': 'assignment approval saved',
    'launch': 'launch recorded',
  };
  const todo = {
    'protected_operation_permission':
        'protected-operation permission is still needed',
    'assignment_approval': 'assignment approval is still needed',
    'launch': 'the assignment is approved but has not launched yet',
  };
  final detail = text(
    result['remaining_detail'],
    text(result['launch_blocked_because']),
  );
  final head =
      'Completed: ${done.isEmpty ? 'nothing yet' : done.map((x) => names[x] ?? x).join('; ')}.';
  if (result['launch_state'] == 'starting') {
    return '$head ${text(result['launch_note'], 'The Bridge is starting the assignment; this page updates when it runs.')}';
  }
  if (remaining.isEmpty) {
    return '$head Execution state: ${text(result['launch_state'], 'recorded')}. Nothing further is needed from you.';
  }
  return '$head Remaining: ${todo[remaining] ?? remaining}.${detail.isEmpty ? '' : ' $detail'}';
}

class _ProposalDecisionPageState extends State<ProposalDecisionPage> {
  MonitorController get c => widget.c;
  Assignment get assignment => widget.assignment;
  String get project => widget.project;
  bool submitting = false;
  String error = '', resultText = '';
  Future<void> submit(Json body) async {
    if (submitting || c.unreconciled.peek().isNotEmpty || c.busy.peek()) return;
    setState(() {
      submitting = true;
      error = '';
    });
    try {
      final result = await c.mutate(
        'approvals/${Uri.encodeComponent(project)}/controls',
        body,
        'decision',
        localOnly: false,
      );
      if (mounted) {
        setState(
          () => resultText =
              journeyResult(result) ??
              switch (text(result['launch_state'])) {
                'queued' => 'Approval recorded. The assignment is queued.',
                'running' => 'Approval recorded. The assignment is running.',
                'blocked' =>
                  '${body['action'] == 'authorize_proposal_scope' ? 'Operation authorization' : 'Assignment approval'} recorded; launch is blocked: ${text(result['launch_blocked_because'])}',
                'approved' =>
                  'Assignment approval is saved; awaiting launch. ${text(result['launch_blocked_because'])}',
                'starting' => text(
                  result['launch_note'],
                  'Approval saved. The Bridge is starting the assignment; this page updates when it runs.',
                ),
                'withdrawn' => 'Withdrawn. This assignment will not launch; the reviewer proposes the next one.',
                'authorized' =>
                  'Protected operation authorized for this exact assignment. ${text(result['launch_blocked_because'])}',
                _ => text(
                  result['launch_state'],
                  'The Bridge recorded your action.',
                ),
              },
        );
      }
    } catch (e) {
      if (mounted) setState(() => error = '$e');
    } finally {
      if (mounted) setState(() => submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Review proposed assignment')),
    body: SelectionArea(
      child: SignalBuilder(
        builder: (context) {
          final owner = c.scope.value,
              control = object(owner?.raw['proposal_approval']),
              current = c.automation.value;
          final exact =
              c.selected.value == project &&
              current?.project == project &&
              current?.assignment?.id == assignment.id &&
              current?.assignment?.state == 'planned' &&
              [
                'pending',
                'approved',
              ].contains(object(current?.assignment?.raw['approval'])['state']);
          final verified =
              exact &&
              owner?.project == project &&
              control['proposal_id'] == assignment.id &&
              text(control['version']).isNotEmpty;
          final scope = object(assignment.raw['scope']),
              operations =
                  (scope['protected_operations'] as List? ?? [])
                      .map((x) => '$x')
                      .toList()
                    ..sort();
          final covered = verified && control['scope_covered'] == true;
          final sameAssignment = current?.assignment?.id == assignment.id;
          final launched =
              sameAssignment && current?.assignment?.state == 'launched';
          final rejectedHere =
              sameAssignment &&
              object(current?.assignment?.raw['approval'])['state'] ==
                  'rejected';
          final withdrawnHere =
              sameAssignment && current?.assignment?.state == 'withdrawn';
          // Stale means genuinely changed or superseded: a launched, rejected or withdrawn proposal is a recorded outcome, not a stale one.
          final stale = !exact && !launched && !rejectedHere && !withdrawnHere;
          final executionId = launched
              ? text(current?.assignment?.executionId)
              : '';
          final execution = executionId.isEmpty
              ? null
              : c.project?.executions
                    .where((e) => e.id == executionId)
                    .firstOrNull;
          final observed = launched
              ? (execution == null
                    ? 'Launch is recorded; the execution state is being refreshed.'
                    : switch (execution.state) {
                        'queued' => 'Queued: accepted by the Bridge, no process start is recorded yet.',
                        'running' => 'Running: observed in progress.',
                        'finalizing' => 'Finalizing: The agent finished and the Bridge is collecting evidence.',
                        'completed' => 'Completed.',
                        _ => executionMeaning(execution),
                      })
              : '';
          final approved =
              object(current?.assignment?.raw['approval'])['state'] ==
              'approved';
          final writable =
              verified &&
              c.canApprove &&
              c.connected.value &&
              !c.busy.value &&
              !submitting &&
              c.unreconciled.value.isEmpty;
          final version = verified
              ? {'proposal_version': control['version']}
              : <String, dynamic>{};
          final projectName =
              c.overview.value?.projects
                  .where((p) => p.id == project)
                  .firstOrNull
                  ?.name ??
              project;
          Future<void> decide(String action) async {
            // Approve (when still pending) and Reject ask first; Withdraw has its own dialog.
            final needsConfirm =
                action == 'reject' || (action == 'approve' && !approved);
            if (needsConfirm &&
                !await confirmProposalDecision(
                  context,
                  project,
                  assignment,
                  approve: action == 'approve',
                  projectName: projectName,
                )) {
              return;
            }
            if (!mounted) return;
            final name = '${action}_proposal';
            await submit({
              'action': name,
              'proposal_id': assignment.id,
              ...version,
              'confirmation': '$name $project ${assignment.id}',
            });
          }

          return pageBody('proposal-review-${assignment.id}', [
            metadata('Project', project),
            metadata('Proposal', assignment.id),
            paragraph(assignment.objective),
            paragraph(assignment.criteria),
            paragraph(
              launched
                  ? 'Approved and launched. This is a successful outcome; nothing further is needed from you for this assignment.'
                  : rejectedHere
                  ? 'You rejected this exact assignment. It will not launch.'
                  : withdrawnHere
                  ? 'You withdrew this assignment. It will not launch; the reviewer proposes the next one.'
                  : exact
                  ? (text(object(control['next'])['blocked_by']).isNotEmpty
                        ? text(object(control['next'])['text'])
                        : approved
                        ? 'Assignment approval is saved. No repeat approval is required; the existing reconciler checks whether it can launch.'
                        : 'Assignment awaiting approval. Approving permits the existing Bridge launch mechanism to start this exact assignment when every safety gate passes.')
                  : 'This saved proposal is no longer awaiting approval. Return to Overview for the current launch state.',
            ),
            if (launched)
              section('Launched', [
                metadata(
                  'Execution',
                  executionId.isEmpty ? 'recorded' : executionId,
                ),
                metadata('Observed state', observed),
                TextButton(
                  onPressed: () =>
                      Navigator.of(context).popUntil((r) => r.isFirst),
                  child: const Text('View current work'),
                ),
              ]),
            if (exact && current!.blocker.isNotEmpty) ...[
              metadata('Current launch status', blockerMessage(current)),
              ExpansionTile(
                key: PageStorageKey('technical-launch-${assignment.id}'),
                title: const Text('Technical details'),
                children: [paragraph(technicalBlocker(current))],
              ),
            ],
            if ((exact || launched) && operations.isNotEmpty)
              section('Approval journey', [
                metadata(
                  '1. Protected-operation permission (${operations.join(', ').replaceAll('_', ' ')})',
                  covered ||
                          launched &&
                              control['proposal_id'] == assignment.id &&
                              control['scope_covered'] == true
                      ? 'Saved for this exact assignment'
                      : launched
                      ? 'Recorded; see Authorizations in Settings'
                      : 'Not yet saved',
                ),
                metadata(
                  '2. Approve starting this exact assignment',
                  approved ? 'Saved' : 'Waiting for you',
                ),
                metadata(
                  '3. Launch',
                  launched
                      ? observed
                      : approved
                      ? (current!.blocker.isNotEmpty
                            ? 'Not started; the current launch status is shown above'
                            : 'Approved; the Bridge will launch it when every safety gate passes')
                      : 'Starts only after step 2',
                ),
                if (!approved && covered)
                  paragraph(
                    'Permission is already saved. One step remains: press the Approve button below to start this assignment.',
                  ),
              ]),

            if (resultText.isNotEmpty) metadata('Result', resultText),
            if (c.notice.value.isNotEmpty && c.notice.value != resultText)
              paragraph(c.notice.value),
            if (submitting) paragraph('Recording your action…'),
            if (error.isNotEmpty && error != c.notice.value) paragraph(error),
            if (c.unreconciled.value.isNotEmpty)
              paragraph(
                'The result is uncertain: the server may have completed this action. The Bridge is re-reading the saved state and will show it here. Nothing is resent automatically, and no action can be sent until that state is shown.',
              ),
            if (approved && !launched)
              paragraph(
                'Approval is recorded. The Bridge will retry eligible launch through its existing reconciler. Any remaining blocker is shown below.',
              ),
            if (stale)
              paragraph(
                'This proposal changed or was superseded since it was shown. Return to Overview and refresh before acting.',
              ),
            if (!c.canApprove)
              paragraph(
                c.overview.value?.owner == true
                    ? 'Your password was accepted, but this Bridge configuration does not enable assignment approval. Signing in again will not enable it.'
                    : 'Approval is unavailable in this session. Sign in as owner and refresh; the Bridge must verify your approval capabilities.',
              ),
            if (c.overview.value?.readOnly == true &&
                (!c.canApprove && c.overview.value?.owner != true ||
                    c.notice.value.contains('session expired')))
              TextButton(
                onPressed: () =>
                    openBrowserLink('/monitor/login', sameTab: true),
                child: const Text('Sign in as owner'),
              ),
            for (final permission in objects(
              control['related_permissions'],
            )) ...[
              metadata(
                'Related operation permission',
                permission['state'] == 'granted'
                    ? 'Approved for its recorded decision'
                    : text(permission['state']),
              ),
              paragraph(
                'Decision: ${permission['decision_id']}\nAuthorization: ${permission['id']}',
              ),
              paragraph(
                'This decision-bound record is preserved. It does not bind the exact assignment text. No new permission is inferred from its wording.',
              ),
            ],
            if (operations.isNotEmpty && exact) ...[
              metadata('Declared protected operations', operations.join(', ')),
              metadata('Exact target', text(scope['protected_target'])),
              paragraph(
                covered
                    ? 'Exact assignment scope is authorized. The existing authorization will be reused.'
                    : 'The launch checker has no valid authorization for this exact assignment scope. Authorize this binding explicitly; the earlier decision is not being repeated or changed.',
              ),
              if (!covered &&
                  verified &&
                  text(control['scope_missing']).isNotEmpty)
                paragraph(text(control['scope_missing'])),
              if (!covered && scope['owner_authorization_id'] != null) ...[
                paragraph(
                  text(object(control['next'])['text']).isNotEmpty
                      ? 'Next: ${object(control['next'])['actor'] == 'owner' ? 'you' : text(object(control['next'])['actor'])}. ${text(object(control['next'])['text'])}'
                      : 'The named authorization does not cover this assignment, and the Bridge cannot say who acts next; reload to refresh.',
                ),
                paragraph(
                  'The named authorization ${scope['owner_authorization_id']} does not cover this target. You can authorize this exact assignment scope below, or update the proposal via propose_next_assignment to match the authorized target.',
                ),
              ],
              if (!covered &&
                  c.overview.value?.readOnly == true &&
                  object(
                        c.overview.value?.raw['capabilities'],
                      )['proposal_scope_authorization'] !=
                      true)
                paragraph(
                  'This session cannot grant this protected-operation authorization. The deployment may explicitly restrict it to the Mac; ordinary assignment approval remains a separate action.',
                ),
              if (!covered &&
                  verified &&
                  object(control['decision_binding'])['state'] !=
                      'reconcilable') ...[
                paragraph(
                  'One confirmation records both: permission for ${operations.join(', ').replaceAll('_', ' ')} limited to the target above, and approval to start this exact assignment once. Nothing else is authorized.',
                ),
                FilledButton(
                  onPressed:
                      writable &&
                          (c.local ||
                              object(
                                    c.overview.value?.raw['capabilities'],
                                  )['proposal_scope_authorization'] ==
                                  true)
                      ? () async {
                          final confirmation =
                              'Authorize and approve $project ${assignment.id} SHA256 ${assignment.raw['sha256']}: ${operations.join(', ')}; target: ${scope['protected_target']}. Start this exact assignment once. No other protected work.';
                          await submit({
                            'action': 'authorize_and_approve_proposal',
                            'proposal_id': assignment.id,
                            ...version,
                            'confirmation': confirmation,
                          });
                        }
                      : null,
                  child: const Text('Approve and start this assignment'),
                ),
                paragraph(
                  'Prefer two separate confirmations? Save only the protected-operation permission now; the assignment stays pending until you approve it.',
                ),
              ],
              if (!covered &&
                  verified &&
                  object(control['decision_binding'])['state'] !=
                      'reconcilable')
                TextButton(
                  onPressed:
                      writable &&
                          (c.local ||
                              object(
                                    c.overview.value?.raw['capabilities'],
                                  )['proposal_scope_authorization'] ==
                                  true)
                      ? () async {
                          final confirmation =
                              'Authorize $project ${assignment.id} SHA256 ${assignment.raw['sha256']}: ${operations.join(', ')}; target: ${scope['protected_target']}. Exact assignment only; no other protected work.';
                          await submit({
                            'action': 'authorize_proposal_scope',
                            'proposal_id': assignment.id,
                            ...version,
                            'confirmation': confirmation,
                          });
                        }
                      : null,
                  child: const Text('Authorize exact assignment scope'),
                ),
            ],
            if (exact && !approved && c.canApprove)
              paragraph(awaitingApprovalText),
            if (exact && (operations.isEmpty || covered || approved))
              // Always shown for an exact proposal; while a Bridge blocker stands it is disabled and the reason is
              // the paragraph above (never a missing button with no explanation).
              FilledButton(
                key: const Key('approve-proposal'),
                onPressed:
                    writable &&
                        (operations.isEmpty || covered) &&
                        text(object(control['next'])['blocked_by']).isEmpty
                    ? () => decide('approve')
                    : null,
                child: Text(
                  approved ? 'Check approved launch' : 'Approve assignment',
                ),
              ),
            if (exact && text(object(control['next'])['blocked_by']).isNotEmpty)
              paragraph(
                'Approve is unavailable while the blocker above stands. ${text(object(control['next'])['actor']) == 'owner' ? 'This one is yours to resolve.' : 'Approving would not start it.'}',
              ),
            if (!approved && exact)
              OutlinedButton(
                key: const Key('reject-proposal'),
                onPressed: writable ? () => decide('reject') : null,
                child: const Text('Reject assignment'),
              ),
            if (exact)
              TextButton(
                key: const Key('withdraw-proposal'),
                onPressed: writable
                    ? () async {
                        final ok = await showDialog<bool>(
                          context: context,
                          builder: (context) => AlertDialog(
                            key: const ValueKey('withdraw-confirmation'),
                            title: const Text('Withdraw this plan?'),
                            content: Text(
                              'This planned assignment will not start${approved ? ', and your saved approval of it no longer applies' : ''}. Its record is kept, and no decision or authorization changes. The reviewer proposes the next assignment.',
                            ),
                            actions: [
                              TextButton(
                                onPressed: () => Navigator.pop(context, false),
                                child: const Text('Keep it'),
                              ),
                              FilledButton(
                                onPressed: () => Navigator.pop(context, true),
                                child: const Text('Withdraw this plan'),
                              ),
                            ],
                          ),
                        );
                        if (ok == true) await decide('withdraw');
                      }
                    : null,
                child: const Text('Withdraw this plan'),
              ),
            section('Complete assignment', [
              paragraph(assignment.instructions),
            ]),
          ]);
        },
      ),
    ),
  );
}

const awaitingApprovalText =
    'This assignment is waiting for your approval. Approving starts it; rejecting starts nothing.';

/// The selected project's planned proposal when it is waiting for the owner's approval and this view may decide it
/// (the Bridge reports assignment approval as available here), else null.
Assignment? proposalAwaitingApproval(MonitorController c) {
  final p = c.project, a = c.automation.value, x = a?.assignment;
  if (p == null || a == null || a.project != p.id || x == null) return null;
  if (x.id.isEmpty || x.state != 'planned') return null;
  if (object(x.raw['approval'])['state'] != 'pending') return null;
  return c.canApprove ? x : null;
}

/// Asks before approving or rejecting [assignment]; true when the owner confirmed.
Future<bool> confirmProposalDecision(
  BuildContext context,
  String project,
  Assignment assignment, {
  required bool approve,
  String? projectName,
}) async {
  final label = approve ? 'Approve assignment' : 'Reject assignment';
  final display = (projectName != null && projectName.trim().isNotEmpty)
      ? projectName.trim()
      : project;
  final technical = [
    'Project: $project',
    if (assignment.id.isNotEmpty) 'Proposal: ${assignment.id}',
    if (assignment.predecessor.isNotEmpty) 'Follows: ${assignment.predecessor}',
  ].join('\n');
  final ok = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('proposal-decision-confirmation'),
      title: Text('$label?'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '$label for $display? ${approve ? 'Approving starts it.' : 'Rejecting starts nothing.'} '
              'Review the full assignment first. Protected operations still need separate authorization.',
            ),
            const SizedBox(height: 8),
            ExpansionTile(
              key: const PageStorageKey('proposal-decision-technical-details'),
              tilePadding: EdgeInsets.zero,
              title: const Text('Technical details'),
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(technical),
                ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context, false),
          child: const Text('Go back'),
        ),
        FilledButton(
          onPressed: () => Navigator.pop(context, true),
          child: Text(label),
        ),
      ],
    ),
  );
  return ok == true;
}

/// Approve / Reject for a proposal waiting for the owner, shown in "What happens next" (the Next Assignment panel).
/// Approve is the primary action; both ask first and use the same versioned approval action as the review page. A
/// proposal that also needs protected-operation permission is decided on its review page instead.
class ProposalApprovalButtons extends StatefulWidget {
  const ProposalApprovalButtons({super.key, required this.c});
  final MonitorController c;
  @override
  State<ProposalApprovalButtons> createState() => _ProposalApprovalButtonsState();
}

class _ProposalApprovalButtonsState extends State<ProposalApprovalButtons> {
  final _sending = signal(false);
  final _result = signal<({String project, String proposal, String text})?>(null);
  MonitorController get c => widget.c;

  @override
  void dispose() {
    _sending.dispose();
    _result.dispose();
    super.dispose();
  }

  Future<void> decide(
    Assignment x,
    Project project,
    String version,
    bool approve,
  ) async {
    if (!await confirmProposalDecision(
      context,
      project.id,
      x,
      approve: approve,
      projectName: project.name,
    )) {
      return;
    }
    if (!mounted) return;
    _sending.value = true;
    _result.value = null;
    final name = approve ? 'approve_proposal' : 'reject_proposal';
    try {
      final r = await c.mutate(
        'approvals/${Uri.encodeComponent(project.id)}/controls',
        {
          'action': name,
          'proposal_id': x.id,
          'proposal_version': version,
          'confirmation': '$name ${project.id} ${x.id}',
        },
        'decision',
        localOnly: false,
      );
      if (mounted) {
        _result.value = (
          project: project.id,
          proposal: x.id,
          text: approve
              ? journeyResult(r) ??
                    text(
                      r['launch_blocked_because'],
                      text(r['launch_state'], 'Approval recorded.'),
                    )
              : 'Assignment rejected. Nothing was started.',
        );
      }
    } catch (e) {
      if (mounted) {
        _result.value = (
          project: project.id,
          proposal: x.id,
          text: 'Decision could not be confirmed: $e',
        );
      }
    } finally {
      if (mounted) _sending.value = false;
    }
  }

  @override
  Widget build(BuildContext context) => SignalBuilder(
    builder: (context) {
      final x = proposalAwaitingApproval(c), p = c.project;
      final outcome = _result.value;
      if (x == null || p == null) {
        return outcome != null && p != null && outcome.project == p.id
            ? paragraph(outcome.text)
            : const SizedBox.shrink();
      }
      final control = object(c.scope.value?.raw['proposal_approval']);
      final version = text(control['version']);
      final verified =
          c.scope.value?.project == p.id &&
          control['proposal_id'] == x.id &&
          version.isNotEmpty;
      final operations =
          object(x.raw['scope'])['protected_operations'] as List? ?? const [];
      final needsPermission =
          operations.isNotEmpty && !(verified && control['scope_covered'] == true);
      final blocked =
          verified && text(object(control['next'])['blocked_by']).isNotEmpty;
      final sending = _sending.value;
      final writable =
          verified &&
          c.connected.value &&
          !c.busy.value &&
          !sending &&
          c.unreconciled.value.isEmpty;
      final shownResult =
          outcome != null && outcome.project == p.id && outcome.proposal == x.id
          ? outcome.text
          : '';
      return Padding(
        key: const Key('proposal-approval'),
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            paragraph(awaitingApprovalText),
            if (needsPermission)
              paragraph(
                'It also needs permission for protected operations; use Review proposed assignment to decide both.',
              ),
            Wrap(
              spacing: 12,
              runSpacing: 8,
              children: [
                FilledButton(
                  key: const Key('next-approve'),
                  onPressed: writable && !needsPermission && !blocked
                      ? () => decide(x, p, version, true)
                      : null,
                  child: const Text('Approve assignment'),
                ),
                OutlinedButton(
                  key: const Key('next-reject'),
                  onPressed: writable ? () => decide(x, p, version, false) : null,
                  child: const Text('Reject assignment'),
                ),
              ],
            ),
            if (sending) paragraph('Recording your decision…'),
            if (shownResult.isNotEmpty) paragraph(shownResult),
          ],
        ),
      );
    },
  );
}

/// "Close all open decisions" for [project]: one confirmation that lists exactly the decisions that will be
/// closed as no longer needed. The list and its version are read from the Bridge now and sent back with the
/// confirmation, so a list that changed meanwhile is refused and nothing is closed.
Future<void> closeAllDecisions(
  BuildContext context,
  MonitorController c,
  String project,
) async {
  final path = 'approvals/${Uri.encodeComponent(project)}/close-all';
  final Json preview;
  try {
    preview = await c.api.get(path);
  } on BridgeFailure catch (e) {
    if (!context.mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('The open decisions could not be read: ${e.message}')),
    );
    return;
  }
  final items = objects(preview['items']);
  if (!context.mounted) return;
  if (items.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('There are no open decisions to close.')),
    );
    return;
  }
  final note = TextEditingController();
  final requestId = 'flutter-close-all-${DateTime.now().microsecondsSinceEpoch}';
  final result = await confirmAction(
    context,
    c,
    title: 'Close all open decisions',
    busyLabel: 'Closing decisions…',
    explanation: [
      'These ${items.length == 1 ? 'decision' : '${items.length} decisions'} will be closed as no longer needed:',
      for (final (i, d) in items.indexed) '${i + 1}. ${plainText(text(d['title']), sentences: 1)}',
      'Each moves to history as closed by you and its record is kept. Nothing is authorized and nothing is started.',
    ].join('\n'),
    details: 'Exact confirmation recorded with your choice:\n${text(preview['confirmation'])}',
    button: 'Close ${items.length == 1 ? 'this decision' : 'all ${items.length} decisions'}',
    note: note,
    action: () => c.mutate(
      path,
      {
        'expected_version': text(preview['version']),
        'confirmation': text(preview['confirmation']),
        'request_id': requestId,
        if (note.text.trim().isNotEmpty) 'comment': note.text.trim(),
      },
      'decision',
      localOnly: false,
    ),
  );
  if (result != null && context.mounted) {
    final closed = (result['closed'] as List?)?.length ?? 0;
    final skipped = (result['skipped'] as List?)?.length ?? 0;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          skipped == 0
              ? 'Closed $closed decision${closed == 1 ? '' : 's'}.'
              : 'Closed $closed. $skipped changed in the meantime and stayed open.',
        ),
      ),
    );
  }
}
