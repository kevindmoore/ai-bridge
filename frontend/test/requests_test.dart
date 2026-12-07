import 'dart:async';

import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/requests.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

/// The Requests card: the running task apart from the waiting requests; each waiting request with a
/// readable title, status, View details and Cancel request; a concise confirmation naming the request;
/// the exact request cancelled and no other; Undo; one submission per confirmation; stale, uncertain
/// and "already started" outcomes explained; the running task never touched.
Json row(String id, String title, int n, {String? status}) => {
  'queue_id': id,
  'request_id': 'op-$id',
  'history': <Json>[],
  'title': title,
  'text': 'The full text of "$title", kept exactly as the owner wrote it.',
  'status': status ?? (n == 1 ? 'waiting_for_running_task' : 'waiting_in_line'),
  'position': n,
  'version': 'v-$id-1',
  'proposal_sha256': 'hash-$id',
  'added_at': '2026-11-14T12:00:0${n}Z',
};

const running = {
  'execution_id': 'e-run',
  'title': 'Finish the evaluation harness',
  'state': 'running',
};

class Fixture {
  Fixture() {
    api.handlers['projects/demo/automation'] = () async => {
      ...fixture.automation('demo'),
      'request_queue': {
        'running': running,
        'waiting': [...waiting],
        'undoable': [...undoable],
        'planned': [...planned],
        'fulfilled': [...fulfilled],
      },
    };
    api.onPost = (path, body, action) async {
      final h = onAction;
      if (h != null) return h(body);
      return {'ok': true};
    };
  }
  final api = fixture.FakeApi(), events = fixture.FakeEvents();
  final waiting = <Json>[
    row('req_a', 'First request', 1),
    row('req_b', 'Second request', 2),
    row('req_c', 'Third request', 3),
  ];
  final undoable = <Json>[];
  final planned = <Json>[];
  final fulfilled = <Json>[];
  Json Function(Json body)? onAction;
}

void main() {
  Future<(Fixture, MonitorController)> mount(
    WidgetTester t,
    double width,
  ) async {
    t.view.physicalSize = Size(width, 1800);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final f = Fixture();
    final c = MonitorController(f.api, f.events);
    await c.start();
    await c.refreshAll();
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(child: RequestsCard(c: c)),
        ),
      ),
    );
    await t.pump();
    return (f, c);
  }

  Future<void> tapKey(WidgetTester t, String key) async {
    await t.ensureVisible(find.byKey(Key(key)));
    await t.tap(find.byKey(Key(key)));
    await t.pumpAndSettle();
  }

  for (final width in [390.0, 1400.0]) {
    testWidgets(
      '${width.toInt()}px: running apart, waiting rows with title, status, View details, Cancel request',
      (t) async {
        await mount(t, width);
        expect(find.text('Requests'), findsOneWidget);
        expect(find.text('In progress now'), findsOneWidget);
        expect(find.byKey(const Key('running-request')), findsOneWidget);
        expect(find.text('Finish the evaluation harness'), findsOneWidget);
        expect(find.text('Waiting (3)'), findsOneWidget);
        for (final title in [
          'First request',
          'Second request',
          'Third request',
        ]) {
          expect(find.text(title), findsOneWidget);
        }
        expect(
          find.text('Next — waits for the task in progress'),
          findsOneWidget,
        );
        expect(find.text('Waiting in line'), findsNWidgets(2));
        expect(find.text('View details'), findsNWidgets(3));
        expect(find.text('Cancel request'), findsNWidgets(3));
        // No identifier in the default view.
        expect(find.textContaining('req_'), findsNothing);
        expect(find.textContaining('hash-'), findsNothing);
        expect(t.takeException(), isNull, reason: 'no overflow');
        // Details show the full saved text, the reviewer step, and identifiers only when opened.
        await tapKey(t, 'details-req_b');
        expect(
          find.textContaining('kept exactly as the owner wrote it'),
          findsOneWidget,
        );
        expect(find.textContaining('waits its turn'), findsOneWidget);
        expect(find.textContaining('hash-req_b'), findsNothing);
        await t.tap(find.text('Technical details'));
        await t.pumpAndSettle();
        expect(find.textContaining('hash-req_b'), findsOneWidget);
      },
    );
  }

  for (final width in [390.0, 1400.0]) {
    testWidgets(
      '${width.toInt()}px: a request carried out by a proven unlinked plan is listed as carried out; an unproven one stays in line with its reason',
      (t) async {
        t.view.physicalSize = Size(width, 1800);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        final f = Fixture();
        f.fulfilled.add({
          ...row('req_r', 'Research reversed conditions offline', 4, status: 'fulfilled'),
          'fulfilled_by': {
            'execution_id': 'exec_research',
            'proposal_id': 'proposal_r',
            'basis': 'The Bridge verified the exact text link.',
          },
        });
        f.waiting[1]['fulfillment_unproven'] = {
          'execution_id': 'exec_other',
          'reason': 'Plan proposal_x has the request\'s title but a different assignment text.',
        };
        final c = MonitorController(f.api, f.events);
        await c.start();
        await c.refreshAll();
        await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: RequestsCard(c: c)))));
        await t.pump();
        expect(find.text('Waiting (3)'), findsOneWidget, reason: 'the carried-out request is not waiting');
        expect(find.text('Carried out (1)'), findsOneWidget);
        expect(find.byKey(const Key('request-fulfilled-req_r')), findsNothing, reason: 'completed history starts collapsed');
        await t.tap(find.text('Carried out (1)'));
        await t.pumpAndSettle();
        expect(find.byKey(const Key('request-fulfilled-req_r')), findsOneWidget);
        expect(find.textContaining('Research reversed conditions offline — by exec_research'), findsOneWidget);
        expect(find.byKey(const Key('request-unproven-req_b')), findsOneWidget);
        expect(find.textContaining('could not prove the link, so it stays in line'), findsOneWidget);
        expect(find.byKey(const Key('cancel-req_r')), findsNothing, reason: 'a carried-out request cannot be cancelled');
        expect(t.takeException(), isNull, reason: 'no overflow');
        await tapKey(t, 'details-req_r');
        expect(find.textContaining('carried out by exec_research'), findsOneWidget);
      },
    );
  }

  testWidgets(
    'the next request, when nothing runs, says the reviewer needs to propose it',
    (t) async {
      final f = Fixture();
      f.waiting[0]['status'] = 'needs_reviewer_proposal';
      t.view.physicalSize = const Size(390, 1800);
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final c = MonitorController(f.api, f.events);
      await c.start();
      await c.refreshAll();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: RequestsCard(c: c)),
          ),
        ),
      );
      await t.pump();
      expect(
        find.text('Next — the reviewer can turn it into a proposal now'),
        findsOneWidget,
      );
      await tapKey(t, 'details-req_a');
      expect(
        find.textContaining('You do not need to type it again'),
        findsOneWidget,
      );
      expect(
        find.textContaining('normal review and approval rules'),
        findsOneWidget,
      );
    },
  );

  for (final width in [390.0, 1400.0]) {
    testWidgets(
      '${width.toInt()}px: cancelling the middle request names it, cancels exactly it, offers Undo',
      (t) async {
        final (f, c) = await mount(t, width);
        final posted = <Json>[];
        f.onAction = (body) {
          posted.add(body);
          final gone = [
            ...f.waiting,
            ...f.undoable,
          ].firstWhere((r) => r['queue_id'] == body['queue_id']);
          if (body['action'] == 'queue_restore') {
            f.undoable.remove(gone);
            f.waiting.insert(1, {
              ...gone,
              'status': 'waiting_in_line',
              'version': 'v-req_b-3',
            });
            return {
              'request': {...gone, 'state': 'waiting'},
              'queue_state': 'waiting',
            };
          }
          if (body['action'] == 'queue_cancel') {
            f.waiting.remove(gone);
            f.undoable.add({
              ...gone,
              'status': 'cancelled',
              'version': 'v-after-cancel',
            });
            return {
              'request': {
                ...gone,
                'state': 'cancelled',
                'version': 'v-after-cancel',
              },
              'queue_state': 'cancelled',
            };
          }
          return {'ok': true};
        };
        await tapKey(t, 'cancel-req_b');
        expect(find.text('Cancel this request?'), findsOneWidget);
        expect(find.textContaining('Cancel “Second request”?'), findsOneWidget);
        expect(
          find.textContaining(
            'task in progress and your other requests are not affected',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining('req_b'),
          findsNothing,
          reason: 'identifiers are under Technical details',
        );
        expect(posted, isEmpty, reason: 'nothing is sent before confirming');
        await t.tap(find.byKey(const Key('confirm-button')));
        await t.pumpAndSettle();
        expect(posted, hasLength(1));
        expect(posted.single['action'], 'queue_cancel');
        expect(posted.single['queue_id'], 'req_b');
        expect(posted.single['proposal_version'], 'v-req_b-1');
        expect(posted.single['confirmation'], 'queue_cancel demo req_b');
        expect(
          find.text('Second request'),
          findsNothing,
          reason: 'removed after the confirmed success',
        );
        expect(find.text('First request'), findsOneWidget);
        expect(find.text('Third request'), findsOneWidget);
        expect(find.text('Waiting (2)'), findsOneWidget);
        expect(
          find.byKey(const Key('running-request')),
          findsOneWidget,
          reason: 'the running task is untouched',
        );
        expect(
          find.textContaining('Cancelled “Second request”.'),
          findsOneWidget,
        );
        // Undo from the notice.
        await t.tap(find.text('Undo').first);
        await t.pumpAndSettle();
        expect(posted.last['action'], 'queue_restore');
        expect(posted.last['queue_id'], 'req_b');
        expect(posted.last['confirmation'], 'queue_restore demo req_b');
        expect(
          posted.where((b) => b['queue_id'] != 'req_b'),
          isEmpty,
          reason: 'no other request was ever addressed',
        );
        expect(c.busy.value, isFalse);
      },
    );
  }

  for (final width in [390.0, 1400.0]) {
    testWidgets(
      '${width.toInt()}px: Move up / Move down reorder one waiting request; why the next one waits; closed requests listed as carried out',
      (t) async {
        final f = Fixture();
        f.waiting[0] = {...row('req_a', 'First request', 1, status: 'waiting_for_owner'), 'waiting_reason': 'It includes significant UI or navigation changes, which needs your approval before it starts.'};
        f.fulfilled.clear();
        t.view.physicalSize = Size(width, 1800);
        t.view.devicePixelRatio = 1;
        addTearDown(t.view.reset);
        f.api.handlers['projects/demo/automation'] = () async => {
          ...fixture.automation('demo'),
          'request_queue': {
            'running': running,
            'waiting': [...f.waiting],
            'undoable': <Json>[],
            'planned': <Json>[],
            'fulfilled': <Json>[],
            'started': [
              {...row('req_old', 'An old finished request', 9, status: 'started'), 'display_status': 'closed_carried_out', 'display_label': 'Closed (carried out)'},
            ],
          },
        };
        final posted = <Json>[];
        f.api.onPost = (path, body, action) async {
          posted.add(body);
          return {'request': {...row('req_b', 'Second request', 1)}, 'queue_state': 'waiting'};
        };
        final c = MonitorController(f.api, f.events);
        await c.start();
        await c.refreshAll();
        await t.pumpWidget(MaterialApp(home: Scaffold(body: SingleChildScrollView(child: RequestsCard(c: c)))));
        await t.pump();
        expect(find.text('Next — waits for you'), findsOneWidget);
        expect(find.textContaining('needs your approval before it starts'), findsOneWidget);
        expect(find.byKey(const Key('move-up-req_a')), findsNothing, reason: 'the first request cannot move up');
        expect(find.byKey(const Key('move-down-req_c')), findsNothing, reason: 'the last request cannot move down');
        expect(find.text('Move up'), findsNWidgets(2));
        expect(find.text('Move down'), findsNWidgets(2));
        expect(find.text('Carried out (1)'), findsOneWidget);
        await tapKey(t, 'move-up-req_b');
        expect(posted, hasLength(1));
        expect(posted.single['action'], 'queue_move');
        expect(posted.single['queue_id'], 'req_b');
        expect(posted.single['direction'], 'up');
        expect(posted.single['proposal_version'], 'v-req_b-1');
        expect(posted.single['confirmation'], 'queue_move demo req_b');
        expect(find.textContaining('Moved “Second request” up'), findsOneWidget);
        expect(find.textContaining('req_'), findsNothing, reason: 'no identifiers in the default view');
        expect(t.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'a double click sends one submission; a stale version is explained and nothing is removed',
    (t) async {
      final (f, _) = await mount(t, 390);
      var posts = 0;
      final gate = Completer<void>();
      f.api.onPost = (path, body, action) async {
        posts++;
        await gate.future;
        throw BridgeFailure(
          'This request changed since you opened it. Refresh the list before cancelling.',
        );
      };
      await tapKey(t, 'cancel-req_a');
      await t.tap(find.byKey(const Key('confirm-button')));
      await t.pump();
      await t.tap(find.byKey(const Key('confirm-button')), warnIfMissed: false);
      await t.pump();
      expect(posts, 1, reason: 'a second click while pending is ignored');
      gate.complete();
      await t.pumpAndSettle();
      expect(posts, 1, reason: 'repeat submission is disabled while pending');
      expect(find.byKey(const Key('confirm-error')), findsOneWidget);
      expect(
        find.textContaining('changed since you opened it'),
        findsOneWidget,
      );
      await t.tap(find.text('Go back'));
      await t.pumpAndSettle();
      expect(
        find.text('First request'),
        findsOneWidget,
        reason: 'a failure removes nothing',
      );
    },
  );

  testWidgets('an uncertain result keeps the request identity on retry', (
    t,
  ) async {
    final (f, _) = await mount(t, 390);
    final ids = <String>[];
    var first = true;
    f.onAction = (body) {
      ids.add('${body['request_id']}');
      if (first) {
        first = false;
        throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
      }
      return {
        'request': {...f.waiting.first, 'state': 'cancelled', 'version': 'v2'},
        'queue_state': 'cancelled',
        'unchanged': true,
      };
    };
    await tapKey(t, 'cancel-req_a');
    await t.tap(find.byKey(const Key('confirm-button')));
    await t.pumpAndSettle();
    expect(find.byKey(const Key('confirm-error')), findsOneWidget);
    expect(ids, hasLength(1));
    await t.tap(find.byKey(const Key('confirm-button')));
    await t.pumpAndSettle();
    expect(ids, hasLength(2), reason: 'the retry was sent');
    expect(
      ids[1],
      ids[0],
      reason:
          'the same request id is retried, so it is recognized, not repeated',
    );
  });

  testWidgets(
    'already started: cancellation did not happen, and the running-task control is separate',
    (t) async {
      final (f, _) = await mount(t, 390);
      f.onAction = (body) => throw BridgeFailure(
        'This request has already started, so it was not cancelled. To stop the running task, use the running-task controls.',
      );
      await tapKey(t, 'cancel-req_a');
      await t.tap(find.byKey(const Key('confirm-button')));
      await t.pumpAndSettle();
      expect(
        find.textContaining('already started, so it was not cancelled'),
        findsOneWidget,
      );
      expect(find.text('Not saved'), findsOneWidget);
      await t.tap(find.text('Go back'));
      await t.pumpAndSettle();
      expect(
        find.byKey(const Key('open-running-task')),
        findsOneWidget,
        reason: 'the existing running-task controls, separately',
      );
    },
  );

  // ----- m100: reliable Add, Cancel and Undo after failures -----

  Future<void> openAdd(WidgetTester t) async {
    await tapKey(t, 'request-add');
    expect(find.text('Add a request'), findsOneWidget);
  }

  Future<void> typeRequest(WidgetTester t, String title, String body) async {
    await t.enterText(find.byKey(const Key('request-title')), title);
    await t.enterText(find.byKey(const Key('request-text')), body);
    await t.pump();
  }

  testWidgets(
    'Add: a validation error keeps the draft; a refused or failed save keeps it editable with the same operation id',
    (t) async {
      final (f, _) = await mount(t, 390);
      final ids = <String>[];
      var attempts = 0;
      f.onAction = (body) {
        ids.add('${body['request_id']}');
        if (++attempts == 1) {
          throw BridgeFailure(
            'The Bridge could not be reached.',
            uncertain: false,
            submission: Submission.notSaved,
          );
        }
        return {
          'request': {
            ...row('req_new', 'Draft title here', 4),
            'state': 'waiting',
          },
          'queue_state': 'waiting',
        };
      };
      await openAdd(t);
      await typeRequest(t, 'ab', 'short');
      await tapKey(t, 'request-add-confirm');
      expect(find.byKey(const Key('request-validation')), findsOneWidget);
      expect(
        find.text('ab'),
        findsOneWidget,
        reason: 'the draft is still there',
      );
      expect(f.api.posted, isEmpty, reason: 'nothing was sent');
      await typeRequest(
        t,
        'Draft title here',
        'A request long enough to be saved exactly as typed.',
      );
      await tapKey(t, 'request-add-confirm');
      expect(find.byKey(const Key('request-error')), findsOneWidget);
      expect(
        find.text('Draft title here'),
        findsOneWidget,
        reason: 'the text stays visible after the failure',
      );
      expect(
        find.text('A request long enough to be saved exactly as typed.'),
        findsOneWidget,
      );
      // Retry without editing: the same operation id; it succeeds and the page closes.
      await tapKey(t, 'request-add-confirm');
      expect(ids, hasLength(2));
      expect(ids[1], ids[0], reason: 'the same operation id is retried');
      expect(find.text('Add a request'), findsNothing);
      expect(find.textContaining('Added “Draft title here”'), findsOneWidget);
      expect(
        find.textContaining(
          'starts only after the task in progress is reviewed',
        ),
        findsOneWidget,
      );
      expect(t.takeException(), isNull);
    },
  );

  testWidgets(
    'Add: editing after a known-unsaved failure starts a new operation (the saved text is never stale)',
    (t) async {
      final (f, _) = await mount(t, 390);
      final ids = <String>[];
      final texts = <String>[];
      var attempts = 0;
      f.onAction = (body) {
        ids.add('${body['request_id']}');
        texts.add('${body['text']}');
        if (++attempts == 1) {
          throw BridgeFailure('Describe the request (10 to 20000 characters).');
        }
        return {
          'request': row('req_new', 'Edited title', 4),
          'queue_state': 'waiting',
        };
      };
      await openAdd(t);
      await typeRequest(
        t,
        'Edited title',
        'First wording of the request text.',
      );
      await tapKey(t, 'request-add-confirm');
      await typeRequest(
        t,
        'Edited title',
        'Second, corrected wording of the request.',
      );
      await tapKey(t, 'request-add-confirm');
      expect(ids, hasLength(2));
      expect(ids[1], isNot(ids[0]));
      expect(texts[1], 'Second, corrected wording of the request.');
    },
  );

  testWidgets(
    'Add: a lost answer after a committed save is reconciled against the saved queue, not resent',
    (t) async {
      final (f, _) = await mount(t, 390);
      var posts = 0;
      String? sentId;
      f.onAction = (body) {
        posts++;
        sentId = '${body['request_id']}';
        // The Bridge recorded it, but the answer was lost.
        f.waiting.add({
          ...row('req_new', 'Lost answer add', 4),
          'request_id': sentId,
          'history': [
            {'state': 'waiting', 'request_id': sentId},
          ],
        });
        throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
      };
      await openAdd(t);
      await typeRequest(
        t,
        'Lost answer add',
        'A request whose answer was lost after it was saved.',
      );
      await tapKey(t, 'request-add-confirm');
      await t.pumpAndSettle();
      expect(
        posts,
        1,
        reason:
            'the saved state shows it was recorded, so nothing is sent again',
      );
      expect(
        find.text('Add a request'),
        findsNothing,
        reason: 'success, the page closed',
      );
      expect(
        find.textContaining('the saved state confirms it was recorded'),
        findsOneWidget,
      );
      expect(
        find.text('Lost answer add'),
        findsOneWidget,
        reason: 'it is in the waiting list',
      );
    },
  );

  testWidgets(
    'Cancel: a lost answer after a committed cancel is reconciled as cancelled, with Undo, and not resent',
    (t) async {
      final (f, _) = await mount(t, 390);
      var posts = 0;
      f.onAction = (body) {
        posts++;
        final gone = f.waiting.firstWhere(
          (r) => r['queue_id'] == body['queue_id'],
        );
        f.waiting.remove(gone);
        f.undoable.add({
          ...gone,
          'status': 'cancelled',
          'version': 'v-after',
          'history': [
            {'state': 'cancelled', 'request_id': '${body['request_id']}'},
          ],
        });
        throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
      };
      await tapKey(t, 'cancel-req_b');
      await t.tap(find.byKey(const Key('confirm-button')));
      await t.pumpAndSettle();
      expect(posts, 1);
      expect(
        find.byKey(const Key('confirm-error')),
        findsNothing,
        reason: 'reconciled to success',
      );
      expect(find.text('Second request'), findsNothing);
      expect(find.textContaining('Cancelled “Second request”'), findsWidgets);
    },
  );

  testWidgets(
    'Cancel: the project and request are captured at the start, whatever is selected afterwards',
    (t) async {
      final (f, c) = await mount(t, 390);
      final posted = <(String, Json)>[];
      f.api.onPost = (path, body, action) async {
        posted.add((path, body));
        return {
          'request': {
            ...f.waiting[1],
            'state': 'cancelled',
            'version': 'v-after',
          },
          'queue_state': 'cancelled',
        };
      };
      await tapKey(t, 'cancel-req_b');
      c.selected.value =
          'other'; // the owner switches project while the confirmation is open
      await t.pump();
      await t.tap(find.byKey(const Key('confirm-button')));
      await t.pumpAndSettle();
      expect(posted, hasLength(1));
      expect(
        posted.single.$1,
        'approvals/demo/controls',
        reason: 'the project the request belongs to',
      );
      expect(posted.single.$2['queue_id'], 'req_b');
      expect(posted.single.$2['confirmation'], 'queue_cancel demo req_b');
    },
  );

  testWidgets(
    'a planned request is shown as planned, not waiting or running, and cannot be cancelled from the list',
    (t) async {
      final (f, _) = await mount(t, 390);
      f.planned.add({
        ...row('req_p', 'Planned request', 0, status: 'planned'),
        'proposal_id': 'proposal_x',
      });
      final c = MonitorController(f.api, f.events);
      await c.start();
      await c.refreshAll();
      await t.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: RequestsCard(c: c)),
          ),
        ),
      );
      await t.pump();
      expect(find.text('Planned from the queue'), findsOneWidget);
      expect(
        find.text(
          'Planned — a proposal exists and follows its normal approval rules',
        ),
        findsOneWidget,
      );
      expect(find.byKey(const Key('cancel-req_p')), findsNothing);
      expect(find.byKey(const Key('details-req_p')), findsOneWidget);
      expect(
        find.text('In progress'),
        findsOneWidget,
        reason: 'only the real task in progress says so',
      );
    },
  );

  // ----- m101: edited drafts and Undo survive uncertain saves -----

  void breakReads(Fixture f) =>
      f.api.handlers['projects/demo/automation'] = () async =>
          throw BridgeFailure('The Bridge could not be reached.');

  void fixReads(Fixture f) =>
      f.api.handlers['projects/demo/automation'] = () async => {
        ...fixture.automation('demo'),
        'request_queue': {
          'running': running,
          'waiting': [...f.waiting],
          'undoable': [...f.undoable],
          'planned': [...f.planned],
        },
      };

  testWidgets(
    'Add: an uncertain save whose check fails, then an edit, then a recorded original: the edit is kept and added once as a separate request',
    (t) async {
      final (f, _) = await mount(t, 390);
      final sent = <Json>[];
      f.onAction = (body) {
        sent.add(body);
        if (sent.length == 1) {
          // Saved by the Bridge, answer lost, and the saved list cannot be read.
          f.waiting.add({
            ...row('req_first', 'Original title', 4),
            'request_id': '${body['request_id']}',
            'history': [
              {'state': 'waiting', 'request_id': '${body['request_id']}'},
            ],
          });
          breakReads(f);
          throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
        }
        return {
          'request': row('req_second', 'Original title', 5),
          'queue_state': 'waiting',
        };
      };
      await openAdd(t);
      await typeRequest(
        t,
        'Original title',
        'The first wording of the request.',
      );
      await tapKey(t, 'request-add-confirm');
      expect(sent, hasLength(1));
      expect(find.byKey(const Key('request-error')), findsOneWidget);
      // The owner edits while it is still unknown whether the first save happened.
      await typeRequest(
        t,
        'Original title',
        'The edited wording of the request.',
      );
      await tapKey(t, 'request-add-confirm');
      expect(
        sent,
        hasLength(1),
        reason: 'nothing is sent while the first attempt is unsettled',
      );
      expect(find.text('Add a request'), findsOneWidget);
      expect(
        find.textContaining(
          'not yet known whether your earlier attempt was saved',
        ),
        findsOneWidget,
      );
      // The Bridge is readable again and shows the original WAS saved.
      fixReads(f);
      await tapKey(t, 'request-add-confirm');
      expect(
        sent,
        hasLength(1),
        reason: 'the edited text is not sent under the original id',
      );
      expect(
        find.text('Add a request'),
        findsOneWidget,
        reason: 'the form is not closed as a success',
      );
      expect(find.byKey(const Key('request-notice')), findsOneWidget);
      expect(
        find.textContaining('Your edited text has NOT been added'),
        findsOneWidget,
      );
      expect(
        find.text('The edited wording of the request.'),
        findsOneWidget,
        reason: 'the edited draft is kept',
      );
      // Deliberately adding the edit: a new operation id and the edited payload.
      await tapKey(t, 'request-add-confirm');
      expect(sent, hasLength(2));
      expect(sent[1]['request_id'], isNot(sent[0]['request_id']));
      expect(sent[1]['text'], 'The edited wording of the request.');
      expect(find.text('Add a request'), findsNothing);
    },
  );

  testWidgets(
    'Add: an uncertain save proved NOT recorded lets an edit start a new operation; an unedited retry reuses the id',
    (t) async {
      final (f, _) = await mount(t, 390);
      final sent = <Json>[];
      f.onAction = (body) {
        sent.add(body);
        if (sent.length <= 2) {
          throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
        }
        return {
          'request': row('req_new', 'Title kept', 4),
          'queue_state': 'waiting',
        };
      };
      await openAdd(t);
      await typeRequest(t, 'Title kept', 'The first wording of the request.');
      await tapKey(
        t,
        'request-add-confirm',
      ); // uncertain, the saved list shows nothing
      await tapKey(t, 'request-add-confirm'); // unedited retry
      expect(
        sent[1]['request_id'],
        sent[0]['request_id'],
        reason: 'an unedited retry keeps the id',
      );
      await typeRequest(t, 'Title kept', 'A second, edited wording of it.');
      await tapKey(t, 'request-add-confirm');
      expect(sent, hasLength(3));
      expect(
        sent[2]['request_id'],
        isNot(sent[0]['request_id']),
        reason: 'proved not recorded: a new operation',
      );
      expect(sent[2]['text'], 'A second, edited wording of it.');
    },
  );

  Future<void> addCancelled(
    WidgetTester t,
    Fixture f,
    MonitorController c,
  ) async {
    f.waiting.removeWhere((r) => r['queue_id'] == 'req_b');
    f.undoable.add({
      ...row('req_b', 'Second request', 2),
      'status': 'cancelled',
      'version': 'v2',
    });
    await c.refreshAll();
    await t.pump();
  }

  testWidgets(
    'Undo: the operation id and payload are kept across an uncertain failure with an unreadable list, and Retry records once',
    (t) async {
      final (f, c) = await mount(t, 390);
      await addCancelled(t, f, c);
      final sent = <Json>[];
      f.onAction = (body) {
        sent.add(body);
        if (sent.length == 1) {
          // Restored by the Bridge, answer lost, saved list unreadable.
          final back = f.undoable.removeAt(0);
          f.waiting.add({
            ...back,
            'status': 'waiting_in_line',
            'history': [
              {'state': 'waiting', 'request_id': '${body['request_id']}'},
            ],
          });
          breakReads(f);
          throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
        }
        return {'request': f.waiting.last, 'queue_state': 'waiting'};
      };
      await tapKey(t, 'undo-req_b');
      expect(
        find.textContaining('Undo may not have been saved'),
        findsOneWidget,
      );
      expect(find.text('Retry'), findsOneWidget);
      fixReads(f);
      await t.tap(find.text('Retry'));
      await t.pumpAndSettle();
      expect(
        sent,
        hasLength(1),
        reason: 'the saved list shows it recorded, so nothing is sent again',
      );
      expect(find.textContaining('Restored “Second request”'), findsOneWidget);
    },
  );

  testWidgets(
    'Undo: a refused or lost undo is retried with the same operation id and payload until confirmed',
    (t) async {
      final (f, c) = await mount(t, 390);
      await addCancelled(t, f, c);
      final sent = <Json>[];
      f.onAction = (body) {
        sent.add(body);
        if (sent.length == 1) {
          throw BridgeFailure(
            'The Bridge could not be reached.',
            submission: Submission.notSaved,
          );
        }
        if (sent.length == 2) {
          throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
        }
        return {
          'request': row('req_b', 'Second request', 2),
          'queue_state': 'waiting',
        };
      };
      await tapKey(t, 'undo-req_b');
      expect(find.textContaining('Not restored'), findsOneWidget);
      for (var attempt = 0; attempt < 2; attempt++) {
        await t.tap(find.text("Retry"));
        for (var i = 0; i < 6; i++) {
          await t.pump(const Duration(seconds: 1));
        }
      }
      expect(sent, hasLength(3));
      expect(
        sent.map((b) => b['request_id']).toSet(),
        hasLength(1),
        reason: 'one identity for every retry',
      );
      expect(
        sent.map((b) => '${b['queue_id']}|${b['proposal_version']}').toSet(),
        hasLength(1),
      );
      expect(find.textContaining('Restored “Second request”'), findsOneWidget);
    },
  );
}
