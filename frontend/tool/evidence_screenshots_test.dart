// Renders the Details test-evidence block from a recorded Monitor payload (never the live Bridge) to PNG files at 390px and desktop.
// Run: flutter test tool/evidence_screenshots_test.dart --dart-define=SUMMARY=<summary.json> --dart-define=SHOTS=<output dir>
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bridge_monitor/ui/dashboard.dart' show workEvidence;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const out = String.fromEnvironment(
  'SHOTS',
  defaultValue: '/tmp/evidence-shots',
);
const summaryPath = String.fromEnvironment('SUMMARY');

Future<void> loadFont(String family, String asset) async {
  final loader = FontLoader(family)..addFont(rootBundle.load(asset));
  await loader.load();
}

void main() {
  setUpAll(() async {
    await loadFont('BridgeSans', 'assets/fonts/Roboto-Regular.ttf');
    await loadFont('MaterialIcons', 'fonts/MaterialIcons-Regular.otf');
  });
  for (final (label, size) in [
    ('390', const Size(390, 1900)),
    ('desktop', const Size(1100, 1500)),
  ]) {
    testWidgets('evidence block at $label', (t) async {
      t.view.physicalSize = size;
      t.view.devicePixelRatio = 1;
      addTearDown(t.view.reset);
      final summary = (jsonDecode(File(summaryPath).readAsStringSync()) as Map)
          .cast<String, dynamic>();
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
              body: SingleChildScrollView(
                padding: const EdgeInsets.all(12),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: workEvidence({'progress': summary['progress']}),
                ),
              ),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      Future<void> shot(String name) => t.runAsync(() async {
        final boundary =
            key.currentContext!.findRenderObject() as RenderRepaintBoundary;
        final image = await boundary.toImage(pixelRatio: 1);
        final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
        Directory(out).createSync(recursive: true);
        File('$out/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
      });
      await shot('evidence_01_collapsed_$label');
      for (final k in ['unknown_checks', 'corrected_failures']) {
        await t.tap(find.byKey(Key('evidence-title-$k')));
        await t.pumpAndSettle();
      }
      await shot('evidence_02_expanded_$label');
    });
  }
}
