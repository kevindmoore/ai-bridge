@Tags(['browser'])
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:test/test.dart';

import 'support_cdp.dart';
import 'support_review.dart';
import 'support.dart';

/// The redesigned Monitor against disposable fixture projects: the Start
/// Task endpoint (authorization, validation, duplicates, successors), the
/// project-scoped page in a real browser (empty projects, switching,
/// notifications, stale data, mobile layout) and state across a restart.
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  late String base;

  Future<void> startStack({
    Map<String, Object?> demoExtra = const {},
    bool allowLaunch = true,
    bool allowStop = true,
  }) async {
    h = await Harness.create(demoExtra: demoExtra);
    h.monitor.automation = h.automation;
    h.monitor.completions = h.store;
    final oauth = OAuthServer(
      storePath: '${h.config.stateDir}/oauth.json',
      passphrase: OwnerPassphrase('${h.config.stateDir}/owner.json'),
      allowedRedirectPrefixes: h.config.allowedRedirectPrefixes,
    );
    server = BridgeHttpServer(
      config: h.config,
      mcp: McpProtocol(h.tools),
      oauth: oauth,
    );
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: monitorWebRoot,
      htmlRoot: htmlMonitorRoot,
      port: () => server.port,
      allowStop: allowStop,
      allowLaunch: allowLaunch,
      launch: (projectId, args) async {
        final out = await h.tools.runOwnerTask({...args, 'project': projectId});
        return out.structured;
      },
    );
    await server.start();
    base = 'http://127.0.0.1:${server.port}';
    client = HttpClient();
  }

  Future<void> stopStack() async {
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  }

  Future<(int, Map<String, dynamic>)> post(
    String path,
    Object? json, {
    Map<String, String> headers = const {},
  }) async {
    final req = await client.postUrl(Uri.parse('$base$path'));
    headers.forEach(req.headers.set);
    req.headers.contentType = ContentType.json;
    if (json is Map && path.endsWith('/tasks')) {
      final project = h.config.project(path.split('/')[4]);
      if (project != null) {
        json = <String, Object?>{
          ...json.cast<String, Object?>(),
          'confirm_workspace': json['confirm_workspace'] ?? project.path,
          'confirm_branch':
              json['confirm_branch'] ??
              await h.manager.gitFor(project).currentBranch(),
          'confirm_relationship':
              json['confirm_relationship'] ??
              (json['follows_execution_id'] == null
                  ? 'new'
                  : '${json['continuation_kind']}:${json['follows_execution_id']}'),
        };
      }
    }
    req.write(jsonEncode(json));
    final res = await req.close();
    final body = await res.transform(utf8.decoder).join();
    return (
      res.statusCode,
      body.startsWith('{')
          ? (jsonDecode(body) as Map).cast<String, dynamic>()
          : {'raw': body},
    );
  }

  Map<String, Object?> task(
    String text, {
    Map<String, Object?> extra = const {},
  }) => {
    'assignment': '$text (routine test assignment)',
    'objective': 'Test objective',
    'acceptance_criteria': 'Test acceptance criteria',
    ...extra,
  };

  Future<(int, Map<String, dynamic>)> start(
    String project,
    Map<String, Object?> body, {
    Map<String, String>? headers,
  }) => post('/monitor/api/projects/$project/tasks', {
    'confirm': project,
    ...body,
  }, headers: headers ?? {'x-bridge-monitor-action': 'launch'});

  Future<Execution> finish(String id) async {
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    return e;
  }

  Map<String, dynamic> overview() =>
      jsonDecode(jsonEncode(h.monitor.overview())) as Map<String, dynamic>;

  Map<String, dynamic> project(String id) => (overview()['projects'] as List)
      .cast<Map<String, dynamic>>()
      .firstWhere((p) => p['id'] == id);

  group('Start Task endpoint', () {
    setUp(() => startStack());
    tearDown(stopStack);

    test('3. a valid task starts through run_claude_task in its own '
        'project and directory', () async {
      final (s, body) = await start('demo', task('MODE=edit please'));
      expect(s, 200, reason: '$body');
      final e = await finish(body['execution_id'] as String);
      expect(e.projectId, 'demo');
      expect(e.state, ExecutionState.completed);
      expect(e.objective, 'Test objective');
      expect(e.launchAuthority, 'manual');
      expect(
        File('${h.tp.projectDir}/lib.txt').readAsStringSync(),
        isNot('original\n'),
      );
      expect(
        File('${h.tp2.projectDir}/lib.txt').readAsStringSync(),
        'original\n',
      );
      expect(h.manager.recent('other'), isEmpty);
    });

    test(
      '4. an empty or incomplete task is rejected and nothing starts',
      () async {
        for (final body in [
          <String, Object?>{},
          task('x')..['assignment'] = '   ',
          task('x')..remove('objective'),
          task('x')..remove('acceptance_criteria'),
          task('x', extra: {'milestone_number': -1}),
          task('x', extra: {'milestone_number': 'two'}),
        ]) {
          final (s, _) = await start('demo', body);
          expect(s, 400, reason: '$body');
        }
        final (short, b) = await start('demo', {
          ...task('x'),
          'assignment': 'too short',
        });
        expect(short, 409, reason: 'the Bridge enforces the minimum: $b');
        expect(h.manager.recent('demo'), isEmpty);
      },
    );

    test('16. unauthorized launches are refused: header, confirmation, '
        'other sites, unknown project, read-only', () async {
      final path = '/monitor/api/projects/demo/tasks';
      final ok = {'confirm': 'demo', ...task('x')};
      expect(
        (await post(path, ok)).$1,
        400,
        reason: 'a form post cannot add the header',
      );
      expect(
        (await post(
          path,
          {...ok, 'confirm': 'other'},
          headers: {'x-bridge-monitor-action': 'launch'},
        )).$1,
        400,
        reason: 'the confirmation names the project',
      );
      expect(
        (await post(
          path,
          ok,
          headers: {'x-bridge-monitor-action': 'automation'},
        )).$1,
        400,
      );
      for (final h in [
        {'origin': 'https://evil.example', 'x-bridge-monitor-action': 'launch'},
        {'sec-fetch-site': 'cross-site', 'x-bridge-monitor-action': 'launch'},
      ]) {
        expect((await post(path, ok, headers: h)).$1, 403, reason: '$h');
      }
      expect(
        (await post(
          path,
          ok,
          headers: {
            'host': 'attacker.example:${server.port}',
            'x-bridge-monitor-action': 'launch',
          },
        )).$1,
        404,
        reason: 'DNS rebinding',
      );
      expect(
        (await post(
          path,
          ok,
          headers: {'cf-ray': 'abc', 'x-bridge-monitor-action': 'launch'},
        )).$1,
        404,
        reason: 'invisible through the tunnel',
      );
      expect(
        (await post(
          '/monitor/api/projects/nope/tasks',
          ok,
          headers: {'x-bridge-monitor-action': 'launch'},
        )).$1,
        404,
      );
      expect(h.manager.recent('demo'), isEmpty);
      expect(h.manager.recent('other'), isEmpty);
    });

    test('6-7. a stopped project refuses a manual start with the '
        'Bridge\'s reason; Resume starts nothing', () async {
      await h.automation.stop('demo', by: 'test');
      final (s, b) = await start('demo', task('blocked'));
      expect(s, 409);
      expect('${b['error']}', contains('No task was started'));
      expect(h.manager.recent('demo'), isEmpty);
      final (r, rb) = await post(
        '/monitor/api/projects/demo/automation',
        {'action': 'resume', 'confirm': 'demo'},
        headers: {'x-bridge-monitor-action': 'automation'},
      );
      expect(r, 200);
      expect(rb['state'], 'enabled');
      expect(
        h.manager.recent('demo'),
        isEmpty,
        reason: 'Resume never launches',
      );
      expect(project('demo')['active_execution'], isNull);
    });

    test('5. a wrong branch is rejected', () async {
      await stopStack();
      await startStack(demoExtra: {'branch': 'release/1'});
      final (s, b) = await start('demo', task('wrong branch'));
      expect(s, 409);
      expect('${b['error']}', contains('is on branch "main"'));
      expect(h.manager.recent('demo'), isEmpty);
      // The unrestricted project still works.
      expect((await start('other', task('fine'))).$1, 200);
    });

    test('8-9. Stop Automation never ends the running task; Stop '
        'Execution never changes automation', () async {
      final (_, a) = await start('demo', task('long MODE=sleep please'));
      final id = a['execution_id'] as String;
      final (_, o) = await start('other', task('long other MODE=sleep please'));
      final stop = await post(
        '/monitor/api/projects/demo/automation',
        {'action': 'stop', 'confirm': 'demo'},
        headers: {'x-bridge-monitor-action': 'automation'},
      );
      expect(stop.$2['state'], 'stopped');
      expect(h.manager.get(id)!.cancelRequested, isFalse);
      expect(h.manager.get(id)!.state, isNot(ExecutionState.cancelled));
      final (s, r) = await post(
        '/monitor/api/executions/$id/stop',
        {'confirm': id},
        headers: {'x-bridge-monitor-action': 'stop'},
      );
      expect(s, 200);
      expect(r['state'], 'cancelled');
      expect(
        r['automation_state'],
        'stopped',
        reason: 'unchanged by the cancel',
      );
      expect(h.automation.stateOf('other'), 'enabled');
      expect(
        h.manager.get(o['execution_id'] as String)!.state,
        isNot(ExecutionState.cancelled),
      );
    });

    test('13. duplicate clicks start exactly one task', () async {
      final results = await Future.wait([
        start('demo', task('double click MODE=sleep please')),
        start('demo', task('double click MODE=sleep please')),
        start('demo', task('double click MODE=sleep please')),
      ]);
      expect(results.where((r) => r.$1 == 200), hasLength(1));
      expect(results.where((r) => r.$1 == 409), hasLength(2));
      expect(h.manager.recent('demo'), hasLength(1));
    });

    test(
      '10. completion, review and successor rules are the Bridge\'s own',
      () async {
        final (_, a) = await start('demo', task('first'));
        final first = await finish(a['execution_id'] as String);
        final row = (project('demo')['executions'] as List).first as Map;
        expect(row['review_status'], 'not_reviewed');
        expect(row['objective'], 'Test objective');
        // A successor of an unreviewed execution is refused by the Bridge.
        final (s1, b1) = await start(
          'demo',
          task('next', extra: {'follows_execution_id': first.id}),
        );
        expect(
          s1,
          409,
          reason: 'an unreviewed predecessor cannot be continued: $b1',
        );
        await h.call('set_review_status', {
          'execution_id': first.id,
          'status': 'reviewed',
          'acceptance_met': true,
        });
        final (approvedStatus, approved) = await start(
          'demo',
          task('next', extra: {'follows_execution_id': first.id}),
        );
        expect(approvedStatus, 200, reason: '$approved');
        await finish(approved['execution_id'] as String);
        // The same predecessor can never get a second successor.
        final (s2, b2) = await start(
          'demo',
          task('another next', extra: {'follows_execution_id': first.id}),
        );
        expect(s2, 409);
        expect(
          '${b2['error']}',
          anyOf(
            contains('already started'),
            contains('latest finalized independent review'),
          ),
        );
        // Another project's execution can never be a predecessor.
        final (s3, b3) = await start(
          'other',
          task('cross', extra: {'follows_execution_id': first.id}),
        );
        expect(s3, 409);
        expect('${b3['error']}', contains('belongs to project'));
        // Review decisions reach the history row.
        await h.call('set_review_status', {
          'project': 'demo',
          'execution_id': first.id,
          'status': 'reviewed',
          'acceptance_met': true,
        });
        final reviewed = ((project('demo')['executions'] as List).cast<Map>())
            .firstWhere((e) => e['id'] == first.id);
        expect(reviewed['review_status'], 'reviewed');
        expect(reviewed['acceptance_met'], isTrue);
      },
    );

    test('launch can be disabled by configuration', () async {
      await stopStack();
      await startStack(allowLaunch: false);
      final (s, b) = await start('demo', task('x'));
      expect(s, 403);
      expect('${b['error']}', contains('allow_launch'));
    });

    test('18. automation state and history survive a restart', () async {
      final (_, a) = await start('demo', task('before restart'));
      await finish(a['execution_id'] as String);
      await h.automation.stop('demo', by: 'test');
      await h.restart();
      expect(h.automation.stateOf('demo'), 'stopped');
      expect(h.automation.stateOf('other'), 'enabled');
      expect(h.manager.get(a['execution_id'] as String), isNotNull);
      h.monitor.automation = h.automation;
      expect(project('demo')['control']['automation_state'], 'stopped');
    });
  });

  // The HTML Monitor at /monitor/html/ (the Flutter Monitor has widget tests
  // in frontend/test).
  group('page in a real browser', () {
    late HeadlessChrome chrome;
    late String demoDone;

    setUpAll(() async {
      await startStack();
      chrome = await HeadlessChrome.start();
      // History in demo, none in other.
      final (_, a) = await start('demo', task('seed history'));
      demoDone = (a['execution_id'] as String);
      await finish(demoDone);
    });
    tearDownAll(() async {
      await chrome.close();
      await stopStack();
    });

    Future<Object?> js(String code) => chrome.eval(code);
    Future<void> open() async {
      await chrome.navigate('$base/monitor/html/');
      await chrome.waitFor(
        "document.getElementById('ph-name') && document.getElementById('ph-name').textContent !== '—'",
      );
    }

    Future<void> choose(String id) async {
      await js(
        "{ const s = document.getElementById('project-select'); s.value = '$id'; s.dispatchEvent(new Event('change')); } true",
      );
    }

    test('1-2, 11-12. selecting projects updates every section; an empty '
        'project is intentional; notifications stay scoped', () async {
      await open();
      await chrome.waitFor(
        "document.getElementById('ph-name').textContent === 'Demo Project'",
      );
      expect(
        await js("document.getElementById('execution-select')"),
        isNull,
        reason: 'no empty execution dropdown',
      );
      await chrome.waitFor(
        "document.querySelectorAll('#history button').length === 1",
      );
      await chrome.waitFor(
        "!document.getElementById('completion-banner').hidden",
      );
      expect(await js("document.getElementById('notif-badge').hidden"), isTrue);
      await choose('other');
      await chrome.waitFor(
        "document.getElementById('ph-name').textContent === 'Other Project'",
      );
      expect(await js("!document.getElementById('ct-empty').hidden"), isTrue);
      expect(
        await js("document.getElementById('ct-empty').textContent"),
        contains('No task has been started for this project.'),
      );
      expect(await js("document.getElementById('history').children.length"), 0);
      expect(
        await js("document.getElementById('completion-banner').hidden"),
        isTrue,
        reason: "demo's finished task must not appear in other's view",
      );
      expect(await js("document.getElementById('columns').hidden"), isTrue);
      expect(
        await js("document.getElementById('start-button').disabled"),
        isFalse,
      );
      // The other project's event is in the global panel, labelled.
      expect(
        await js("document.getElementById('notif-badge').textContent"),
        '1',
      );
      await js("document.getElementById('notif-button').click(); true");
      expect(
        await js("document.getElementById('notif-list').textContent"),
        contains('Demo Project'),
      );
      await choose('demo');
      await chrome.waitFor(
        "!document.getElementById('completion-banner').hidden",
      );
    });

    test('Start Task from the browser: validation, review step, one launch '
        'despite a double click, confirmed state', () async {
      await open();
      await choose('other');
      await chrome.waitFor(
        "document.getElementById('ph-name').textContent === 'Other Project'",
      );
      await js("document.getElementById('start-button').click(); true");
      expect(
        await js("!document.getElementById('start-modal').hidden"),
        isTrue,
      );
      expect(
        await js("document.getElementById('st-project').textContent"),
        'Other Project',
      );
      // Task-type eligibility loads before the Review button is enabled.
      await chrome.waitFor(
        "document.getElementById('st-next').disabled === false",
      );
      // Empty form: validation, no request.
      await js("document.getElementById('st-next').click(); true");
      expect(
        await js("document.getElementById('st-assignment-error').textContent"),
        contains('complete assignment'),
      );
      await js('''
        document.getElementById('st-assignment').value = '# Objective\\nGreeting\\n# Assignment\\nEdit lib.txt with a greeting for the redesign test. MODE=edit\\n# Acceptance criteria\\nlib.txt changed';
        document.getElementById('st-objective').value = 'Greeting';
        document.getElementById('st-criteria').value = 'lib.txt changed';
        document.getElementById('st-number').value = '3';
        document.getElementById('st-name').value = 'Greeting work';
        document.getElementById('st-next').click(); true''');
      expect(await js("!document.getElementById('st-step2').hidden"), isTrue);
      expect(
        await js(
          "document.getElementById('st-assignment-preview').textContent",
        ),
        contains('MODE=edit'),
      );
      // A double click on the confirm button.
      await js(
        "{ const b = document.getElementById('st-confirm'); b.click(); b.click(); } true",
      );
      await chrome.waitFor("document.getElementById('start-modal').hidden");
      await chrome.waitFor(
        "document.getElementById('history').children.length === 1",
      );
      expect(h.manager.recent('other'), hasLength(1));
      expect(h.manager.recent('other').single.milestoneNumber, 3);
      expect(
        await js("document.getElementById('ct-title').textContent"),
        'Greeting',
      );
      expect(
        await js("document.getElementById('ph-chips').textContent"),
        contains('Milestone 3'),
      );
      await finish(h.manager.recent('other').single.id);
    });

    test('a refusal from the Bridge is shown and starts nothing', () async {
      await h.automation.stop('other', by: 'test');
      await open();
      await choose('other');
      await chrome.waitFor(
        "document.getElementById('start-button').disabled === true",
      );
      expect(
        await js("document.getElementById('ct-note').textContent"),
        contains('Automation is stopped'),
      );
      await h.automation.resume(
        'other',
        by: 'test',
        userRequest: 'Resume for the next test.',
      );
    });

    test(
      '15, 14. a lost connection is flagged instead of shown as live data',
      () async {
        await open();
        final long = await start('demo', task('long MODE=sleep please'));
        final id = long.$2['execution_id'] as String;
        await chrome.waitFor(
          "document.getElementById('ct-state').textContent.toUpperCase().includes('RUNNING')",
        );
        expect(
          await js("document.getElementById('stop-button').hidden"),
          isFalse,
        );
        await js('Layout.bridge(false); true');
        expect(await js("document.getElementById('ct-stale').hidden"), isFalse);
        expect(
          await js("document.getElementById('ct-stale').textContent"),
          contains('connection to the Bridge was lost'),
        );
        await js('Layout.bridge(true); true');
        await chrome.waitFor("document.getElementById('ct-stale').hidden");
        // Stale API responses never overwrite a newer selection.
        await js("window.__monitor.guard.invalidateAll(); true");
        await h.manager.stop(id);
        await finish(id);
        await chrome.waitFor("document.getElementById('stop-button').hidden");
      },
    );

    test('17. phone, tablet and desktop widths: no page-wide horizontal '
        'scroll, key controls visible, diagnostics collapsed', () async {
      for (final (w, hgt, mobile) in [
        (375, 812, true),
        (768, 1024, false),
        (1440, 900, false),
      ]) {
        await chrome.send('Emulation.setDeviceMetricsOverride', {
          'width': w,
          'height': hgt,
          'deviceScaleFactor': 1,
          'mobile': mobile,
        });
        await open();
        expect(
          await js(
            'document.documentElement.scrollWidth <= document.documentElement.clientWidth + 1',
          ),
          isTrue,
          reason: 'width $w',
        );
        expect(
          await js("document.getElementById('diagnostics').open"),
          isFalse,
        );
        expect(
          await js(
            '''(() => { const r = document.getElementById('start-button').getBoundingClientRect();
          return r.width > 0 && r.right <= innerWidth && (innerWidth > 640 || r.height >= 40); })()''',
          ),
          isTrue,
          reason: 'width $w',
        );
        final top =
            await js(
                  "document.getElementById('current-task').getBoundingClientRect().top",
                )
                as num;
        expect(
          top,
          lessThan(hgt),
          reason: 'Current Task starts on the first screen at $w',
        );
        expect(
          await js('parseFloat(getComputedStyle(document.body).fontSize)'),
          greaterThanOrEqualTo(15),
        );
      }
      await chrome.send('Emulation.clearDeviceMetricsOverride');
    });

    test('keyboard: the project list and history are reachable and the '
        'dialogs trap Escape', () async {
      await open();
      expect(
        await js(
          '''[...document.querySelectorAll('button, select, input, summary')].filter(e => e.tabIndex < 0 && !e.disabled && e.offsetParent).length''',
        ),
        0,
      );
      await js("document.getElementById('start-button').click(); true");
      await js(
        "document.getElementById('start-modal').dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', bubbles: true})); true",
      );
      expect(await js("document.getElementById('start-modal').hidden"), isTrue);
      expect(
        await js("document.activeElement.id"),
        'start-button',
        reason: 'focus returns to the opener',
      );
      expect(await js("document.getElementById('app').inert"), isFalse);
    });
  });
}
