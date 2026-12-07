import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/monitor/monitor_view_cache.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_review.dart';

/// The owner's rule (2026-11-15): nothing is rebuilt on a schedule; a change
/// notifies the page. Views are built once per state revision and shared; an
/// open page receives an update only when something changed, including state
/// another process wrote; the read after an owner action is never stale.
void main() {
  group('ViewCache', () {
    test('builds once per revision, shared; a change rebuilds; a failed build '
        'is not kept', () async {
      var revision = 0, builds = 0;
      final views = ViewCache(() => revision);
      Future<int> build() async => ++builds;
      expect(
        await Future.wait([views.get('k', build), views.get('k', build)]),
        [1, 1],
      );
      expect(views.sync('s', () => ++builds), 2);
      expect(views.sync('s', () => ++builds), 2);
      revision++;
      expect(await views.get('k', build), 3);
      var fail = true;
      Future<int> flaky() async =>
          fail ? throw StateError('transient') : ++builds;
      await expectLater(views.get('f', flaky), throwsStateError);
      fail = false;
      expect(await views.get('f', flaky), 4, reason: 'failure not cached');
    });
  });

  group('the Monitor over HTTP', () {
    late Harness h;
    late BridgeHttpServer server;
    late HttpClient client;
    late Execution root;

    setUp(() async {
      h = await Harness.create();
      h.monitor
        ..automation = h.automation
        ..completions = h.store
        ..approvals = OwnerDecisionCenter(h.decisions);
      root = await h.run('Change-driven fixture root MODE=edit');
      await h.completion(root);
      server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
      server.monitor = MonitorRoutes(
        service: h.monitor,
        peer: LocalPeer(
          uid: 501,
          retryDelay: Duration.zero,
          lookup: (_, _) async => (uid: 501, conclusive: true),
        ),
        webRoot: legacyMonitorWebRoot,
        port: () => server.port,
        allowLaunch: true,
        launch: (p, args) async =>
            (await h.tools.runOwnerTask({...args, 'project': p})).structured,
      );
      await server.start();
      client = HttpClient();
    });
    tearDown(() async {
      client.close(force: true);
      await server.close();
      await h.shutdown();
      h.dispose();
    });

    Uri at(String path) =>
        Uri.parse('http://127.0.0.1:${server.port}/monitor/api/$path');

    Future<Map<String, Object?>> get(String path) async {
      final r = await (await client.getUrl(at(path))).close();
      return (jsonDecode(await r.transform(utf8.decoder).join()) as Map)
          .cast<String, Object?>();
    }

    /// Every server-sent event of [path], recorded from the first byte.
    Future<_Sse> listen(String path) async {
      final sse = _Sse(HttpClient());
      addTearDown(() => sse.client.close(force: true));
      final res = await (await sse.client.getUrl(at(path))).close();
      var event = 'message';
      res
          .transform(utf8.decoder)
          .transform(const LineSplitter())
          .listen((line) {
            if (line.startsWith('event: ')) event = line.substring(7);
            if (line.startsWith('data: ')) {
              final d = jsonDecode(line.substring(6));
              if (d is Map) sse.add(event, d);
              event = 'message';
            }
          }, onError: (_) {});
      return sse;
    }

    test('an open page is updated on a change, and receives nothing while '
        'nothing changes', () async {
      final page = await listen('bridge-events');
      await page.next('overview', from: 0);
      final quiet = page.all.length;
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(page.count('overview', from: quiet), 0, reason: 'no change, no update');
      final mark = page.all.length;
      h.automation.pause('demo', by: 'fixture owner');
      final update = await page.next('overview', from: mark);
      final demo = (update.$2['projects'] as List).cast<Map>().firstWhere(
        (p) => p['id'] == 'demo',
      );
      expect((demo['automation'] as Map)['state'], 'paused');
    });

    test('state another process writes is a change the page receives',
        () async {
      final page = await listen('bridge-events');
      final first = await page.next('overview', from: 0);
      final before = first.$2['revision'] as int;
      final mark = page.all.length;
      // As `./bridge` (another process) would: the automation record on disk.
      final file = File('${h.config.stateDir}/automation/demo.json');
      final stored = file.existsSync()
          ? (jsonDecode(file.readAsStringSync()) as Map)
          : <String, Object?>{};
      file
        ..parent.createSync(recursive: true)
        ..writeAsStringSync(
          jsonEncode({...stored, 'state': 'stopped', 'by': 'another process'}),
        );
      final update = await page.next('overview', from: mark);
      expect(update.$2['revision'] as int, greaterThan(before));
      final demo = (update.$2['projects'] as List).cast<Map>().firstWhere(
        (p) => p['id'] == 'demo',
      );
      expect((demo['automation'] as Map)['state'], 'stopped');
    });

    test('the read after an owner action is never the view from before it',
        () async {
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': root.id,
        'assignment': 'The next change-driven fixture step. MODE=edit',
        'objective': 'Next fixture step',
        'acceptance_criteria': 'Fixture evidence complete.',
      });
      // Read (and cache) the views the page polls.
      expect(
        ((await get('projects/demo/automation'))['planned_assignment']
            as Map)['status'],
        'planned',
      );
      await get('approvals');
      final plan = h.automation.read('demo')['planned'] as Map;
      final q = await client.postUrl(at('approvals/demo/controls'));
      q.headers
        ..set('origin', 'http://127.0.0.1:${server.port}')
        ..set('x-bridge-monitor-action', 'decision')
        ..contentType = ContentType.json;
      q.write(
        jsonEncode({
          'action': 'withdraw_proposal',
          'proposal_id': plan['proposal_id'],
          'proposal_version': canonicalSha256(plan),
          'confirmation': 'withdraw_proposal demo ${plan['proposal_id']}',
        }),
      );
      final r = await q.close();
      expect(r.statusCode, 200, reason: await r.transform(utf8.decoder).join());
      expect(
        ((await get('projects/demo/automation'))['planned_assignment']
            as Map)['status'],
        'withdrawn',
      );
      final controls = ((await get('approvals'))['owner_controls'] as List)
          .cast<Map>()
          .firstWhere((p) => p['project'] == 'demo');
      expect(
        ((controls['automation'] as Map)['planned_assignment'] as Map)['status'],
        'withdrawn',
      );
    });

    test('a finished execution\'s live view stays quiet until its review '
        'changes', () async {
      final views = server.monitor!.api.views;
      final live = await listen('executions/${root.id}/stream');
      final page = await listen('bridge-events');
      await live.next('summary', from: 0);
      await page.next('overview', from: 0);
      // File events about the fixture's own setup writes arrive with the OS's
      // delivery latency (FSEvents, up to about a second); let them settle.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final built = views.builds, quiet = live.all.length;
      await Future<void>.delayed(const Duration(seconds: 4));
      expect(live.count('summary', from: quiet), 0);
      expect(
        views.builds,
        built,
        reason: 'nothing is rebuilt while nothing changes (the summary was '
            'formerly rebuilt every 3 s per open view)',
      );
      final mark = live.all.length;
      await h.call('set_review_status', {
        'execution_id': root.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      await live.next('summary', from: mark);
      expect(views.builds, greaterThan(built), reason: 'a change rebuilds');
    });
  });
}

/// A recorded event stream: nothing that arrives before a test looks is lost.
class _Sse {
  _Sse(this.client);
  final HttpClient client;
  final all = <(String, Map)>[];
  final _added = StreamController<void>.broadcast();

  void add(String name, Map data) {
    all.add((name, data));
    _added.add(null);
  }

  int count(String name, {int from = 0}) =>
      all.skip(from).where((e) => e.$1 == name).length;

  /// The first [name] event at or after index [from].
  Future<(String, Map)> next(
    String name, {
    required int from,
    Duration timeout = const Duration(seconds: 5),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      for (var i = from; i < all.length; i++) {
        if (all[i].$1 == name) return all[i];
      }
      final left = deadline.difference(DateTime.now());
      if (left.isNegative) throw TimeoutException('no "$name" event');
      await _added.stream.first.timeout(left, onTimeout: () {});
    }
  }
}
