import 'package:flutter/material.dart';

import '../data/bridge_api.dart';
import '../data/models.dart';
import '../state/monitor_controller.dart';
import 'common.dart';

/// Sends and reconciles the owner's request actions (Add, Cancel, Undo). Every action names the
/// project it was started for and keeps one operation id for all its retries, so a repeated
/// submission is recognized by the Bridge, and an uncertain result is settled against the
/// authoritative saved state before anything is sent again.
class RequestActions {
  const RequestActions(this.c);
  final MonitorController c;

  static String newOperationId() =>
      'req-${DateTime.now().microsecondsSinceEpoch}';

  static String _path(String project) =>
      'approvals/${Uri.encodeComponent(project)}/controls';

  Future<Json> send(
    String project,
    String action,
    Json extra,
    String operationId,
  ) => c.mutate(
    _path(project),
    {'action': action, 'request_id': operationId, ...extra},
    'decision',
    localOnly: false,
  );

  /// The request row the saved queue holds for [project] whose own id, or any history entry, carries
  /// [operationId]: proof that the operation was recorded. Null when the saved state does not show it
  /// (or cannot be read for this project).
  Future<Json?> recorded(String project, String operationId) async =>
      (await settle(project, operationId)).row;

  /// Re-reads the saved state and reports whether that read succeeded ([readable]) and the row
  /// that proves [operationId] was recorded, if any. An unreadable state proves nothing either way.
  Future<({bool readable, Json? row})> settle(
    String project,
    String operationId,
  ) async {
    if (c.selected.peek() != project) return (readable: false, row: null);
    final readable = await c.reconcile();
    if (c.selected.peek() != project) return (readable: false, row: null);
    final queue = object(c.automation.value?.raw['request_queue']);
    for (final list in ['waiting', 'planned', 'undoable', 'started', 'fulfilled']) {
      for (final row in objects(queue[list])) {
        if (text(row['request_id']) == operationId ||
            objects(row['history'])
                .any((h) => text(h['request_id']) == operationId)) {
          return (readable: readable, row: row);
        }
      }
    }
    return (readable: readable, row: null);
  }

  // The operation ids of actions that have not been confirmed yet, per controller, keyed by the
  // exact action (project, request and version): a retry reuses them, success releases them.
  static final _retained = Expando<Map<String, String>>();

  /// [sendReconciled] for an action whose operation id survives failures: the first attempt makes
  /// the id, every retry reuses it and first checks the saved state for it, success releases it.
  Future<Json> sendRetained(
    String project,
    String action,
    Json extra,
    String key,
  ) async {
    final held = _retained[c] ??= {};
    final retry = held.containsKey(key);
    final operationId = held[key] ??= newOperationId();
    if (retry) {
      final proof = await settle(project, operationId);
      if (proof.row != null) {
        held.remove(key);
        return {
          'request': proof.row,
          'queue_state': text(proof.row!['status']),
          'unchanged': true,
          'reconciled': true,
        };
      }
    }
    final result = await sendReconciled(project, action, extra, operationId);
    held.remove(key);
    return result;
  }

  /// [send], but a lost or uncertain answer is first reconciled: if the saved state shows the
  /// operation was recorded, that is the success (nothing is sent twice); otherwise the original
  /// failure stands and a retry reuses the same operation id.
  Future<Json> sendReconciled(
    String project,
    String action,
    Json extra,
    String operationId,
  ) async {
    try {
      return await send(project, action, extra, operationId);
    } on BridgeFailure catch (e) {
      if (!e.uncertain) rethrow;
      final row = await recorded(project, operationId);
      if (row == null) rethrow;
      return {
        'request': row,
        'queue_state': text(row['status']),
        'unchanged': true,
        'reconciled': true,
      };
    }
  }
}

/// The Add form. Its text stays visible and editable after any failure; its operation id is kept
/// across retries; its resources are released with the page.
class AddRequestPage extends StatefulWidget {
  const AddRequestPage({super.key, required this.c, required this.project});
  final MonitorController c;

  /// The project the owner was looking at when they pressed Add; the request goes there, whatever
  /// is selected later.
  final String project;

  @override
  State<AddRequestPage> createState() => _AddRequestPageState();
}

class _AddRequestPageState extends State<AddRequestPage> {
  final _title = TextEditingController(), _body = TextEditingController();
  var _operationId = RequestActions.newOperationId();
  var _submitting = false;
  Object? _error;
  String _validation = '';

  /// What the last attempt sent, and whether its outcome is still unknown (uncertain, not yet
  /// proved recorded or not). An unsettled attempt is settled before anything else is sent.
  ({String title, String text})? _attempt;
  var _unsettled = false;
  String _notice = '';

  @override
  void dispose() {
    _title.dispose();
    _body.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_submitting ||
        widget.c.busy.peek() ||
        (widget.c.unreconciled.peek().isNotEmpty && !_unsettled)) {
      return;
    }
    final title = _title.text.trim(), body = _body.text.trim();
    if (title.length < 3 || title.length > 120) {
      setState(
        () => _validation =
            'Give the request a short title (3 to 120 characters).',
      );
      return;
    }
    if (body.length < 10) {
      setState(
        () => _validation = 'Describe the request (at least 10 characters).',
      );
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
      _validation = '';
      _notice = '';
    });
    final actions = RequestActions(widget.c);
    try {
      final previous = _attempt;
      final edited =
          previous != null &&
          (previous.title != title || previous.text != body);
      if (previous != null && _unsettled) {
        // The earlier attempt may have been saved. Settle THAT operation and payload first; the
        // edited text is never sent under its id, and never discarded.
        final proof = await actions.settle(widget.project, _operationId);
        if (!mounted) return;
        if (!proof.readable) {
          setState(
            () => _error = BridgeFailure(
              'It is not yet known whether your earlier attempt was saved, and the saved list could not be read. Nothing was sent. Your text is still here; press Add again when the Bridge is reachable.',
              submission: Submission.notSubmitted,
              retryable: true,
            ),
          );
          return;
        }
        if (proof.row != null) {
          if (!edited) {
            Navigator.pop(context, {
              'request': proof.row,
              'queue_state': text(proof.row!['status']),
              'unchanged': true,
              'reconciled': true,
            });
            return;
          }
          // Recorded as first written; the edit stays in the form as a separate, new request.
          _operationId = RequestActions.newOperationId();
          _attempt = null;
          _unsettled = false;
          setState(
            () => _notice =
                '“${previous.title}” had already been saved by your earlier attempt. Your edited text has NOT been added. Press Add again to add the edited text as a separate request, or Cancel to leave it out.',
          );
          return;
        }
        _unsettled =
            false; // proven not recorded: the original operation is closed
      }
      if (edited) _operationId = RequestActions.newOperationId();
      _attempt = (title: title, text: body);
      final result = await actions.sendReconciled(
        widget.project,
        'queue_request',
        {
          'proposal_version': 'new',
          'title': title,
          'text': body,
          'confirmation': 'queue_request ${widget.project}',
        },
        _operationId,
      );
      if (mounted) Navigator.pop(context, result);
    } on BridgeFailure catch (e) {
      // An uncertain answer stays unsettled until the saved state proves it either way.
      _unsettled = e.uncertain;
      if (mounted) setState(() => _error = e);
    } catch (e) {
      if (mounted) setState(() => _error = e);
    } finally {
      if (mounted) setState(() => _submitting = false);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('Add a request')),
    body: pageBody('add-request', [
      paragraph(
        'Describe what should be done. It waits in line behind the running task and is turned into a proposal after that task is reviewed; you do not need to type it again.',
      ),
      TextField(
        key: const Key('request-title'),
        controller: _title,
        enabled: !_submitting,
        decoration: const InputDecoration(labelText: 'Short title'),
      ),
      const SizedBox(height: 12),
      TextField(
        key: const Key('request-text'),
        controller: _body,
        enabled: !_submitting,
        minLines: 4,
        maxLines: 12,
        decoration: const InputDecoration(labelText: 'What should be done'),
      ),
      const SizedBox(height: 12),
      if (_validation.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(
            _validation,
            key: const Key('request-validation'),
            style: const TextStyle(color: Color(0xffff9a9a)),
          ),
        ),
      if (_notice.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: Text(_notice, key: const Key('request-notice')),
        ),
      if (_error != null) ActionError(_error!, key: const Key('request-error')),
      FilledButton(
        key: const Key('request-add-confirm'),
        onPressed: _submitting ? null : _submit,
        child: Text(_submitting ? 'Adding…' : 'Add to the waiting list'),
      ),
      TextButton(
        onPressed: _submitting ? null : () => Navigator.pop(context),
        child: const Text('Cancel'),
      ),
    ]),
  );
}
