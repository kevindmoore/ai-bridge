import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

import '../data/bridge_api.dart';
import '../data/models.dart';
import '../state/monitor_controller.dart';

Widget section(String title, List<Widget> children, {Widget? trailing}) =>
    Padding(
      padding: const EdgeInsets.symmetric(vertical: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  title,
                  style: const TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              ?trailing,
            ],
          ),
          const SizedBox(height: 10),
          ...children,
        ],
      ),
    );
Widget paragraph(String value) => Padding(
  padding: const EdgeInsets.only(bottom: 10),
  child: Text(value, style: const TextStyle(height: 1.55)),
);
Widget metadata(String label, String value) => Padding(
  padding: const EdgeInsets.only(bottom: 10),
  child: Text(
    '$label: $value',
    style: const TextStyle(color: Color(0xffa7b5c0), height: 1.5),
  ),
);

/// Readable line length on ultrawide displays; every page body is bounded to it.
const overviewMaxWidth = 1200.0;
Widget contentFrame(Widget child, {double maxWidth = double.infinity}) => Align(
  alignment: Alignment.topCenter,
  child: ConstrainedBox(
    constraints: BoxConstraints(maxWidth: maxWidth),
    child: SizedBox(width: double.infinity, child: child),
  ),
);
// Disclosure tiles need their own PageStorageKey: under this scroll view's PageStorageKey any other key
// makes a tile read the stored scroll offset (a double) as its expanded state (a bool) and throw.
Widget pageBody(
  String key,
  List<Widget> children, {
  double maxWidth = overviewMaxWidth,
}) => LayoutBuilder(
  builder: (context, box) => SizedBox(
    width: box.maxWidth,
    child: SingleChildScrollView(
      key: PageStorageKey(key),
      padding: const EdgeInsets.fromLTRB(24, 12, 24, 32),
      child: contentFrame(
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: children,
        ),
        maxWidth: maxWidth,
      ),
    ),
  ),
);
void openPage(BuildContext context, String title, Widget body) =>
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => Scaffold(
          appBar: AppBar(title: Text(title)),
          body: SelectionArea(child: body),
        ),
      ),
    );
Future<Json?> confirmAction(
  BuildContext context,
  MonitorController c, {
  required String title,
  required String explanation,
  required String button,
  required Future<Json> Function() action,
  String busyLabel = 'Waiting for Bridge…',
  // The complete technical scope, behind a closed "Technical details" section
  // shown before the button, so it is always available before consent.
  String details = '',
  // The step the action is on (checking, submitting, confirming), shown on
  // the button while it runs; [busyLabel] when it names none.
  ValueListenable<String>? progress,
  // An optional one-line note the owner may add before confirming; its text is
  // read by [action] when it runs.
  TextEditingController? note,
  String noteLabel = 'Reason (optional)',
}) => Navigator.of(context).push<Json>(
  MaterialPageRoute(
    builder: (_) => _ConfirmPage(
      c: c,
      title: title,
      explanation: explanation,
      button: button,
      busyLabel: busyLabel,
      action: action,
      details: details,
      progress: progress,
      note: note,
      noteLabel: noteLabel,
    ),
  ),
);

class _ConfirmPage extends StatefulWidget {
  const _ConfirmPage({
    required this.c,
    required this.title,
    required this.explanation,
    required this.button,
    required this.busyLabel,
    required this.action,
    this.details = '',
    this.progress,
    this.note,
    this.noteLabel = 'Reason (optional)',
  });
  final TextEditingController? note;
  final String noteLabel;
  final MonitorController c;
  final String title, explanation, button, busyLabel, details;
  final Future<Json> Function() action;
  final ValueListenable<String>? progress;
  @override
  State<_ConfirmPage> createState() => _ConfirmPageState();
}

class _ConfirmPageState extends State<_ConfirmPage> {
  Object? error;
  final _errorKey = GlobalKey();

  /// Set synchronously by the click, before any await, so a second click can never start a second action.
  bool submitting = false;
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: Text(widget.title)),
    body: SelectionArea(
      child: pageBody('confirm', [
        paragraph(widget.explanation),
        if (widget.details.trim().isNotEmpty)
          ExpansionTile(
            key: const PageStorageKey('confirm-technical-details'),
            title: const Text('Technical details'),
            children: [paragraph(widget.details)],
          ),
        if (widget.note != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 12),
            child: TextField(
              key: const Key('confirm-note'),
              controller: widget.note,
              maxLength: 200,
              maxLines: 1,
              decoration: InputDecoration(labelText: widget.noteLabel),
            ),
          ),
        // Directly above the button that failed, announced, and scrolled
        // into view.
        if (error != null) ActionError(error!, key: _errorKey),
        SignalBuilder(
          builder: (context) => FilledButton(
            key: const Key('confirm-button'),
            onPressed:
                submitting ||
                    widget.c.busy.value ||
                    widget.c.unreconciled.value.isNotEmpty
                ? null
                : () async {
                    if (submitting ||
                        widget.c.busy.peek() ||
                        widget.c.unreconciled.peek().isNotEmpty) {
                      return;
                    }
                    setState(() {
                      submitting = true;
                      error = null;
                    });
                    try {
                      final r = await widget.action();
                      if (context.mounted) Navigator.pop(context, r);
                    } catch (e) {
                      if (mounted) {
                        setState(() => error = e);
                        WidgetsBinding.instance.addPostFrameCallback((_) {
                          final shown = _errorKey.currentContext;
                          if (shown != null && shown.mounted) {
                            Scrollable.ensureVisible(
                              shown,
                              alignmentPolicy: ScrollPositionAlignmentPolicy
                                  .keepVisibleAtEnd,
                            );
                          }
                        });
                      }
                    } finally {
                      if (mounted) setState(() => submitting = false);
                    }
                  },
            child: ValueListenableBuilder<String>(
              valueListenable: widget.progress ?? ValueNotifier(''),
              builder: (context, step, _) => Text(
                submitting
                    ? (step.isEmpty ? widget.busyLabel : step)
                    : widget.c.busy.value
                    ? 'Waiting for another action to finish…'
                    : widget.c.unreconciled.value.isNotEmpty
                    ? 'Checking an earlier action…'
                    : widget.button,
              ),
            ),
          ),
        ),
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Go back'),
        ),
      ]),
    ),
  );
}

/// A failed owner action, stated plainly: what happened to the submission
/// first, then why, with the technical facts behind a closed section.
class ActionError extends StatelessWidget {
  const ActionError(this.error, {super.key});
  final Object error;

  @override
  Widget build(BuildContext context) {
    final f = error is BridgeFailure ? error as BridgeFailure : null;
    final submission = f?.submission ?? Submission.notSaved;
    final unknown = submission == Submission.unknown;
    final color = unknown ? const Color(0xffe8c06a) : const Color(0xffff9a9a);
    final headline = switch (submission) {
      Submission.notSubmitted => 'Nothing was submitted',
      Submission.notSaved => 'Not saved',
      Submission.unknown => 'Not confirmed yet: checking whether it was saved',
    };
    final message =
        f?.message ??
        'The Monitor could not complete this action. Nothing is shown as saved.';
    final details = f == null ? '$error' : f.details;
    return Semantics(
      liveRegion: true,
      container: true,
      label: '$headline. $message',
      child: Container(
        key: const Key('confirm-error'),
        width: double.infinity,
        margin: const EdgeInsets.only(bottom: 12),
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: color.withValues(alpha: .12),
          borderRadius: BorderRadius.circular(8),
          border: Border.all(color: color, width: 1.5),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(
                  unknown ? Icons.hourglass_top : Icons.error_outline,
                  color: color,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    headline,
                    style: TextStyle(
                      fontWeight: FontWeight.w700,
                      color: color,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(message, style: const TextStyle(height: 1.5)),
            if (details.trim().isNotEmpty)
              Material(
                type: MaterialType.transparency,
                child: Theme(
                  data: Theme.of(context)
                      .copyWith(dividerColor: Colors.transparent),
                  child: ExpansionTile(
                    key: const PageStorageKey('confirm-error-details'),
                    tilePadding: EdgeInsets.zero,
                    title: const Text('Technical details'),
                    children: [
                      Align(
                        alignment: Alignment.centerLeft,
                        // Selectable through the page's SelectionArea.
                        child: Text(details),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }
}

Widget previewText(String value) => Padding(
  padding: const EdgeInsets.only(bottom: 10),
  child: Text(
    value,
    maxLines: 3,
    overflow: TextOverflow.ellipsis,
    style: const TextStyle(height: 1.55),
  ),
);
