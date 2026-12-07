// Renders the Requests card from fixture state (never the live Bridge) to PNG files at desktop and 390px.
// Run: flutter test tool/requests_screenshots_test.dart --dart-define=SHOTS=<output dir>
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:bridge_monitor/ui/requests.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/requests_test.dart' show Fixture, row;

const out = String.fromEnvironment(
  'SHOTS',
  defaultValue: '/tmp/requests-shots',
);

Future<void> loadFont(String family, String asset) async {
  final loader = FontLoader(family)..addFont(rootBundle.load(asset));
  await loader.load();
}

Future<void> shot(WidgetTester t, GlobalKey key, String name) async {
  await t.runAsync(() async {
    final boundary =
        key.currentContext!.findRenderObject() as RenderRepaintBoundary;
    final image = await boundary.toImage(pixelRatio: 1);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    Directory(out).createSync(recursive: true);
    File('$out/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

void main() {
  setUpAll(() async {
    await loadFont('BridgeSans', 'assets/fonts/Roboto-Regular.ttf');
    await loadFont('MaterialIcons', 'fonts/MaterialIcons-Regular.otf');
  });
  for (final (label, size) in [
    ('390', const Size(390, 900)),
    ('desktop', const Size(1100, 800)),
  ]) {
    testWidgets('requests screens at $label', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final f = Fixture();
      f.onAction = (body) {
        final gone = [
          ...f.waiting,
          ...f.undoable,
        ].firstWhere((r) => r['queue_id'] == body['queue_id']);
        f.waiting.remove(gone);
        f.undoable.add({...gone, 'status': 'cancelled', 'version': 'v2'});
        return {
          'request': {...gone, 'state': 'cancelled', 'version': 'v2'},
          'queue_state': 'cancelled',
        };
      };
      final c = MonitorController(f.api, f.events);
      await c.start();
      await c.refreshAll();
      final key = GlobalKey();
      await t.pumpWidget(
        RepaintBoundary(
          key: key,
          child: MaterialApp(
            theme: ThemeData.dark(useMaterial3: true).copyWith(
              textTheme: Typography.material2021().white.apply(
                fontFamily: 'BridgeSans',
              ),
            ),
            home: Scaffold(
              body: SingleChildScrollView(child: RequestsCard(c: c)),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await shot(t, key, 'requests_01_list_$label');
      await t.tap(find.byKey(const Key('cancel-req_b')));
      await t.pumpAndSettle();
      await shot(t, key, 'requests_02_confirm_$label');
      await t.tap(find.byKey(const Key('confirm-button')));
      await t.pumpAndSettle();
      await shot(t, key, 'requests_03_after_cancel_undo_$label');
      // Add fails: the draft stays visible and editable, with the error beside the button.
      f.onAction = (body) => throw BridgeFailure(
        'The Bridge could not be reached. Your text is still here.',
      );
      await t.tap(find.byKey(const Key('request-add')));
      await t.pumpAndSettle();
      await t.enterText(
        find.byKey(const Key('request-title')),
        'Update the evaluation notes',
      );
      await t.enterText(
        find.byKey(const Key('request-text')),
        'Rewrite the evaluation notes so they match the latest results, keeping every number exact.',
      );
      await t.pump();
      await t.tap(find.byKey(const Key('request-add-confirm')));
      await t.pumpAndSettle();
      await shot(t, key, 'requests_04_add_failed_draft_kept_$label');
      await t.pumpWidget(const SizedBox());
    });
  }

  testWidgets('recovery states at 390: edited draft kept, Undo retry', (
    t,
  ) async {
    t.view.physicalSize = const Size(390, 900);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    final f = Fixture();
    final readable = f.api.handlers['projects/demo/automation']!;
    f.undoable.add({
      ...f.waiting.removeAt(1),
      'status': 'cancelled',
      'version': 'v2',
    });
    final c = MonitorController(f.api, f.events);
    await c.start();
    await c.refreshAll();
    final key = GlobalKey();
    await t.pumpWidget(
      RepaintBoundary(
        key: key,
        child: MaterialApp(
          theme: ThemeData.dark(useMaterial3: true).copyWith(
            textTheme: Typography.material2021().white.apply(
              fontFamily: 'BridgeSans',
            ),
          ),
          home: Scaffold(
            body: SingleChildScrollView(child: RequestsCard(c: c)),
          ),
        ),
      ),
    );
    await t.pumpAndSettle();
    f.onAction = (body) =>
        throw BridgeFailure('The Bridge could not be reached.');
    await t.tap(find.byKey(const Key('undo-req_b')));
    await t.pumpAndSettle();
    await shot(t, key, 'requests_05_undo_retry_390');
    // Add: saved by the Bridge, answer lost; the owner edits; the edit is kept, not discarded.
    f.onAction = (body) {
      f.waiting.add({
        ...row('req_new', 'Evaluation notes', 4),
        'request_id': '${body['request_id']}',
        'history': [
          {'state': 'waiting', 'request_id': '${body['request_id']}'},
        ],
      });
      f.api.handlers['projects/demo/automation'] = () async =>
          throw BridgeFailure('The Bridge could not be reached.');
      throw BridgeFailure(BridgeApi.uncertainMessage, uncertain: true);
    };
    await t.tap(find.byKey(const Key('request-add')));
    await t.pumpAndSettle();
    await t.enterText(
      find.byKey(const Key('request-title')),
      'Evaluation notes',
    );
    await t.enterText(
      find.byKey(const Key('request-text')),
      'Rewrite the evaluation notes to match the latest results.',
    );
    await t.pump();
    await t.tap(find.byKey(const Key('request-add-confirm')));
    await t.pumpAndSettle();
    await t.enterText(
      find.byKey(const Key('request-text')),
      'Rewrite the evaluation notes, now also listing the open questions.',
    );
    f.api.handlers['projects/demo/automation'] =
        readable; // the Bridge is reachable again
    await t.pump();
    await t.tap(find.byKey(const Key('request-add-confirm')));
    for (var i = 0; i < 6; i++) {
      await t.pump(const Duration(seconds: 1));
    }
    await shot(t, key, 'requests_06_edited_draft_kept_390');
    await t.pumpWidget(const SizedBox());
  });
}
