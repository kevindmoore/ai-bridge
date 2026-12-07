// Renders the Overview from fixture state (never the live Bridge) to PNG files.
// Run: flutter test tool/overview_screenshots_test.dart --dart-define=SHOTS=<output dir>
import 'dart:io';
import 'dart:ui' as ui;

import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/main.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support.dart' as fixture;

const out = String.fromEnvironment(
  'SHOTS',
  defaultValue: '/tmp/overview-shots',
);
const reason =
    "Owner must choose whether the new search index should ship behind a feature flag. Additionally propose_next_assignment with exact corrected plan failed: 'This build target is not supported by the existing deploy adapter.' No proposal registered and no successor launched. Existing exact-plan authorizations cover other assignments only. Do not bypass the adapter or approve on owner behalf.";
const title =
    'Fix pagination and result ordering on the search results page.';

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

Json project(List<Json> executions) => {
  'id': 'demo',
  'name': 'Example Project',
  'automation': {'state': 'enabled'},
  'autonomy': {'enabled': true},
  'executions': executions,
};

Future<void> scene(
  WidgetTester t,
  String name,
  Size size, {
  required List<Json> executions,
  Json post = const {},
  Json progress = const {},
  Json summary = const {},
  Json? review,
}) async {
  t.view.physicalSize = size;
  t.view.devicePixelRatio = 1;
  addTearDown(t.view.resetPhysicalSize);
  addTearDown(t.view.resetDevicePixelRatio);
  final api = fixture.FakeApi()
    ..current = {
      'read_only': false,
      'allow_launch': true,
      'allow_stop': true,
      'projects': [project(executions)],
    };
  api.handlers['projects/demo/automation'] = () async => {
    ...fixture.automation('demo'),
    if (post.isNotEmpty) 'post_review': post,
  };
  if (review != null) {
    api.handlers['executions/${review['execution_id']}/review'] = () async =>
        review;
  }
  final c = MonitorController(api, fixture.FakeEvents());
  await c.start();
  await t.pump();
  final key = GlobalKey();
  await t.pumpWidget(
    RepaintBoundary(
      key: key,
      child: BridgeApp(controller: c, start: false),
    ),
  );
  await c.refresh();
  c.progress.value = progress;
  if (summary.isNotEmpty) c.resultSummary.value = summary;
  await t.pumpAndSettle();
  await shot(t, key, name);
  await t.pumpWidget(const SizedBox());
}

void main() {
  setUpAll(() async {
    await loadFont('BridgeSans', 'assets/fonts/Roboto-Regular.ttf');
    await loadFont('MaterialIcons', 'fonts/MaterialIcons-Regular.otf');
  });
  final finished = DateTime.utc(2026, 11, 2, 19, 57, 41),
      started = DateTime.utc(2026, 11, 2, 19, 33, 18);
  final done = {
    'id': 'e1',
    'objective': title,
    'lifecycle': 'completed',
    'created_at': '2026-11-02T19:33:17Z',
    'started_at': started.toIso8601String(),
    'finished_at': finished.toIso8601String(),
    'review_status': 'reviewed',
    'acceptance_met': true,
  };
  final reviewDone = {
    'project': 'demo',
    'execution_id': 'e1',
    'status': 'reviewed',
    'decision': {
      'status': 'reviewed',
      'acceptance_met': true,
      'at': '2026-11-02T20:00:25Z',
      'note': 'ACCEPTED: pagination fix verified by its tests;',
    },
  };
  final blockedProgress = {
    'execution': {'id': 'e1'},
    'progress': {
      'completed': 7,
      'total': 8,
      'tests': {
        'latest_cases': {'passed': 139, 'failed': 0},
      },
    },
  };
  final blockedSummary = {
    'execution': {'id': 'e1', 'project_id': 'demo'},
    'delivery': {
      'stages': [
        {
          'id': 'completed',
          'label': 'Execution completed',
          'state': 'done',
          'at': '2026-11-02T19:57:41Z',
        },
        {
          'id': 'webhook',
          'label': 'Event delivered to ChatGPT (webhook)',
          'state': 'done',
          'detail': 'HTTP 200: ChatGPT received the event',
        },
        {'id': 'review', 'label': 'ChatGPT review', 'state': 'accepted'},
      ],
    },
  };
  final post = {'state': 'waiting_for_owner', 'reason': reason};
  for (final (n, s) in [
    ('desktop-1440', const Size(1440, 1500)),
    ('phone-390', const Size(390, 2600)),
  ]) {
    testWidgets(
      'blocked $n',
      (t) => scene(
        t,
        'blocked-$n',
        s,
        executions: [done],
        post: post,
        progress: blockedProgress,
        summary: blockedSummary,
        review: reviewDone,
      ),
    );
    testWidgets('running $n', (t) async {
      final run = {
        'id': 'run',
        'objective': 'Add the search index migration and its tests.',
        'lifecycle': 'running',
        'created_at': '2026-11-02T21:00:00Z',
        'started_at': DateTime.now()
            .toUtc()
            .subtract(const Duration(minutes: 12))
            .toIso8601String(),
      };
      await scene(
        t,
        'running-$n',
        s,
        executions: [run, done],
        review: reviewDone,
        progress: {
          'execution': {'id': 'run'},
          'progress': {
            'last_progress': 'Running the focused regression tests',
            'last_progress_at': DateTime.now()
                .toUtc()
                .subtract(const Duration(seconds: 40))
                .toIso8601String(),
            'current_milestone': 'Tests',
          },
        },
      );
    });
  }
  testWidgets(
    'no task desktop',
    (t) => scene(
      t,
      'no-task-desktop-1440',
      const Size(1440, 900),
      executions: const [],
    ),
  );
}
