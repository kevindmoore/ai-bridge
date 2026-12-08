import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/canonical.dart';
import 'package:ai_bridge/src/review/request_queue.dart';
import 'package:test/test.dart';

import 'support.dart';
import 'support_review.dart';

const host = 'owner-fixture.example.com',
    password = 'explicit fixture owner passphrase';
const owner = {'channel': 'monitor', 'authenticated': true, 'access': 'remote'};

/// The owner's waiting requests: stored in full and in order next to the single plan, cancellable one
/// at a time without touching the running task or any other request, undoable for ten minutes, and
/// never launched by queuing, cancelling or undoing. Claiming is the one atomic hand-over to the
/// reviewer's proposal path, with the existing gates (nothing running, no plan waiting, first in line).
void main() {
  late Harness h;
  late BridgeHttpServer server;
  late HttpClient client;
  var clock = DateTime.utc(2026, 11, 14, 12);
  late RequestQueue q;

  setUp(() async {
    clock = DateTime.utc(2026, 11, 14, 12);
    h = await Harness.create();
    q = RequestQueue(h.automation, now: () => clock);
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = OwnerDecisionCenter(h.decisions);
    final pass = OwnerPassphrase('${h.config.stateDir}/remote-owner.json')
      ..set(password);
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor =
        MonitorRoutes(
            service: h.monitor,
            webRoot: monitorWebRoot,
            port: () => server.port,
            allowStop: true,
            allowLaunch: true,
            launch: (p, args) async => (await h.tools.runOwnerTask({
              ...args,
              'project': p,
            })).structured,
          )
          ..remote = RemoteMonitorAccess(
            hostname: host,
            sessionsPath: '${h.config.stateDir}/remote-sessions.json',
            passphrasePath: pass.path,
            checkOwner: pass.verify,
          );
    await server.start();
    await server.startRelay(0, host);
    client = HttpClient();
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  });

  Future<({int code, String body, HttpHeaders headers})> send(
    String path, {
    String? token,
    Map? body,
    String? form,
  }) async {
    final r = await client.openUrl(
      'POST',
      Uri.parse('http://127.0.0.1:${server.relayPort}$path'),
    );
    r.followRedirects = false;
    r.headers
      ..set('host', host)
      ..set('x-forwarded-for', '203.0.113.9')
      ..set('x-forwarded-proto', 'https')
      ..set('origin', 'https://$host')
      ..set('x-bridge-monitor-action', 'decision');
    if (token != null) r.headers.set('cookie', '$remoteSessionCookie=$token');
    if (form != null) {
      r.headers.contentType = ContentType(
        'application',
        'x-www-form-urlencoded',
      );
      r.write(form);
    } else if (body != null) {
      r.headers.contentType = ContentType.json;
      r.write(jsonEncode(body));
    }
    final a = await r.close();
    return (
      code: a.statusCode,
      headers: a.headers,
      body: await a.transform(utf8.decoder).join(),
    );
  }

  Future<String> login() async {
    final a = await send(
      '/monitor/login',
      form: Uri(queryParameters: {'passphrase': password}).query,
    );
    return a.headers['set-cookie']!.single
        .split(';')
        .first
        .substring('$remoteSessionCookie='.length);
  }

  Map add(String title, {String? id}) => q.enqueue(
    'demo',
    title: title,
    text:
        'Full text of the request "$title": do exactly this, with every detail kept.',
    requestId: id ?? 'req-id-$title',
    caller: owner,
  );

  List<String> waiting() => [
    for (final e in (q.view('demo')['waiting'] as List))
      '${(e as Map)['title']}',
  ];
  Map<String, Object?> entry(String queueId) =>
      (h.automation.read('demo')['queue'] as List)
          .cast<Map>()
          .firstWhere((e) => e['queue_id'] == queueId)
          .cast();
  Future<void> busy() async => h.manager.start(
    'demo',
    'Long work. MODE=sleep DELAY=30',
    allowRepeat: true,
  );
  String guarded() => [
    for (final f in [
      'decisions/demo.json',
      'decisions/demo-authorizations.json',
    ])
      if (File('${h.config.stateDir}/$f').existsSync())
        File('${h.config.stateDir}/$f').readAsStringSync(),
  ].join('\n');

  Map cancelBody(Map e, {String? id}) => {
    'action': 'queue_cancel',
    'queue_id': e['queue_id'],
    'proposal_version': e['version'],
    'request_id': id ?? 'cancel-${e['queue_id']}',
    'confirmation': 'queue_cancel demo ${e['queue_id']}',
  };

  test(
    'requests queue while another task runs, in order, with their full text, beside the plan',
    () async {
      await busy();
      final running = h.manager.activeFor('demo')!;
      final a = add('First'), b = add('Second'), c = add('Third');
      expect(waiting(), ['First', 'Second', 'Third']);
      expect(
        h.manager.activeFor('demo')!.id,
        running.id,
        reason: 'the running task is untouched',
      );
      expect(
        h.automation.read('demo')['planned'],
        isNull,
        reason: 'no plan was written or overwritten',
      );
      final view = q.view('demo');
      expect((view['running'] as Map)['execution_id'], running.id);
      expect(entry('${a['queue_id']}')['text'], contains('every detail kept'));
      final statuses = [
        for (final e in view['waiting'] as List) (e as Map)['status'],
      ];
      expect(statuses, [
        'waiting_for_running_task',
        'waiting_in_line',
        'waiting_in_line',
      ]);
      expect({a['queue_id'], b['queue_id'], c['queue_id']}, hasLength(3));
    },
  );

  test(
    'the queue survives reload and restart: stored in the control record, same order and text',
    () async {
      final a = add('Kept one'), b = add('Kept two');
      final raw =
          jsonDecode(
                File(
                  '${h.config.stateDir}/automation/demo.json',
                ).readAsStringSync(),
              )
              as Map;
      expect((raw['queue'] as List).map((e) => (e as Map)['title']), [
        'Kept one',
        'Kept two',
      ]);
      final fresh = RequestQueue(
        h.automation,
        now: () => clock,
      ); // a new process reads the same file
      expect(
        [
          for (final e in fresh.view('demo')['waiting'] as List)
            (e as Map)['queue_id'],
        ],
        [a['queue_id'], b['queue_id']],
      );
      expect(
        entry('${a['queue_id']}')['proposal_sha256'],
        RequestQueue.proposalHash(entry('${a['queue_id']}')),
      );
    },
  );

  for (final (name, index) in [('first', 0), ('middle', 1), ('last', 2)]) {
    test(
      'cancelling the $name waiting request changes only that request',
      () async {
        await busy();
        final rows = [add('One'), add('Two'), add('Three')];
        final target = rows[index];
        final before = guarded();
        final done = q.cancel(
          'demo',
          '${target['queue_id']}',
          version: '${target['version']}',
          requestId: 'c1',
          caller: owner,
        );
        expect(done['state'], 'cancelled');
        final remaining = ['One', 'Two', 'Three']..removeAt(index);
        expect(waiting(), remaining);
        expect(
          h.manager.activeFor('demo'),
          isNotNull,
          reason: 'the running task keeps running',
        );
        for (final other in rows.where((r) => r != target)) {
          expect(entry('${other['queue_id']}')['state'], 'waiting');
          expect(
            entry('${other['queue_id']}')['history'],
            hasLength(1),
            reason: 'others untouched',
          );
        }
        expect(
          entry('${target['queue_id']}')['history'],
          hasLength(2),
          reason: 'kept, not deleted',
        );
        expect(
          entry('${target['queue_id']}')['text'],
          contains('every detail kept'),
        );
        expect(
          guarded(),
          before,
          reason: 'decisions and authorizations untouched',
        );
      },
    );
  }

  test(
    'undo restores the same request to its place within ten minutes, never after',
    () async {
      final a = add('Alpha'), b = add('Bravo'), c = add('Charlie');
      final cancelled = q.cancel(
        'demo',
        '${b['queue_id']}',
        version: '${b['version']}',
        requestId: 'c',
        caller: owner,
      );
      expect(waiting(), ['Alpha', 'Charlie']);
      expect((q.view('demo')['undoable'] as List), hasLength(1));
      clock = clock.add(const Duration(minutes: 9, seconds: 59));
      final back = q.restore(
        'demo',
        '${b['queue_id']}',
        version: '${cancelled['version']}',
        requestId: 'u',
        caller: owner,
      );
      expect(back['state'], 'waiting');
      expect(waiting(), [
        'Alpha',
        'Bravo',
        'Charlie',
      ], reason: 'original position');
      expect(
        entry('${b['queue_id']}')['proposal_sha256'],
        b['proposal_sha256'],
        reason: 'the request itself is unchanged',
      );
      // Cancel again; the window now expires.
      final again = q.cancel(
        'demo',
        '${b['queue_id']}',
        version: '${back['version']}',
        requestId: 'c2',
        caller: owner,
      );
      clock = clock.add(const Duration(minutes: 10, seconds: 1));
      expect(
        () => q.restore(
          'demo',
          '${b['queue_id']}',
          version: '${again['version']}',
          requestId: 'u2',
          caller: owner,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('undo time'),
          ),
        ),
      );
      expect(waiting(), ['Alpha', 'Charlie']);
      expect((q.view('demo')['undoable'] as List), isEmpty);
      expect(a['queue_id'], isNot(c['queue_id']));
    },
  );

  test(
    'stale versions are refused and change nothing; duplicates record once',
    () async {
      final a = add('Only');
      final stale = '${a['version']}';
      final done = q.cancel(
        'demo',
        '${a['queue_id']}',
        version: stale,
        requestId: 'x1',
        caller: owner,
      );
      final again = q.cancel(
        'demo',
        '${a['queue_id']}',
        version: stale,
        requestId: 'x1',
        caller: owner,
      );
      expect(again['unchanged'], isTrue);
      expect(
        entry('${a['queue_id']}')['history'],
        hasLength(2),
        reason: 'one cancellation record',
      );
      expect(
        () => q.cancel(
          'demo',
          '${a['queue_id']}',
          version: stale,
          requestId: 'x2',
          caller: owner,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('already cancelled'),
          ),
        ),
      );
      final b = add('Second');
      expect(
        () => q.cancel(
          'demo',
          '${b['queue_id']}',
          version: 'not-the-version',
          requestId: 'x3',
          caller: owner,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('changed since'),
          ),
        ),
      );
      expect(entry('${b['queue_id']}')['state'], 'waiting');
      final dup = add('Second', id: 'req-id-Second');
      expect(dup['unchanged'], isTrue);
      expect(
        (h.automation.read('demo')['queue'] as List),
        hasLength(2),
        reason: 'a repeated submission adds nothing',
      );
      expect(done['state'], 'cancelled');
    },
  );

  // ----- End to end through the real reviewer path (fake task execution, isolated state) -----

  Future<Execution> completedAndReviewed(
    String prompt, {
    bool accepted = true,
  }) async {
    final e = await h.run(prompt);
    await h.completion(e);
    await h.call('set_review_status', {
      'execution_id': e.id,
      'status': accepted ? 'reviewed' : 'needs_correction',
      'acceptance_met': accepted,
    });
    return e;
  }

  Future<Map<String, Object?>> proposeQueued(
    String queueId,
    String follows, {
    Map<String, Object?> extra = const {},
  }) => h.tool('propose_next_assignment', {
    'project': 'demo',
    'queue_id': queueId,
    'follows_execution_id': follows,
    'acceptance_criteria':
        'The request is done exactly as written and its checks pass.',
    ...extra,
  });

  Map<String, Object?> planned() =>
      (h.automation.read('demo')['planned'] as Map).cast();
  Map nextForReviewer() =>
      h.automation.requests.view('demo')['next_for_reviewer'] as Map;
  Map approveBody(Map p) => {
    'action': 'approve_proposal',
    'proposal_id': p['proposal_id'],
    'proposal_version': canonicalSha256(p),
    'confirmation': 'approve_proposal demo ${p['proposal_id']}',
  };
  const path = '/monitor/api/approvals/demo/controls';

  test(
    'a queued request goes through review, a fresh proposal, exact approval and launch; two requests with a review between',
    timeout: const Timeout(Duration(minutes: 4)),
    () async {
      await completedAndReviewed('Root work');
      // A short, clean fake task (three stream lines, one second apart) so it is running while the
      // requests are added, then finishes with a successful result.
      final stream = File('${h.tp.root.path}/busy_stream.jsonl')
        ..writeAsStringSync(
          '${[
            {'type': 'system', 'subtype': 'init', 'session_id': 'sess-busy', 'model': 'fake-model', 'permissionMode': 'auto'},
            {
              'type': 'assistant',
              'message': {
                'role': 'assistant',
                'content': [
                  {'type': 'text', 'text': 'Working on it.'},
                ],
              },
            },
            {'type': 'result', 'subtype': 'success', 'is_error': false, 'result': 'Done.', 'session_id': 'sess-busy', 'num_turns': 1},
          ].map(jsonEncode).join('\n')}\n',
        );
      final busy = h.manager.start(
        'demo',
        'Busy work. MODE=replayfile FILE=${stream.path} DELAY=1',
        allowRepeat: true,
      );
      final a = h.automation.requests.enqueue(
        'demo',
        title: 'Request alpha',
        text: 'Alpha: do exactly this alpha work with every detail.',
        requestId: 'req-int-alpha',
        caller: owner,
      );
      final b = h.automation.requests.enqueue(
        'demo',
        title: 'Request bravo',
        text: 'Bravo: do exactly this bravo work with every detail.',
        requestId: 'req-int-bravo',
        caller: owner,
      );
      final before = File(
        '${h.config.stateDir}/automation/demo.json',
      ).readAsStringSync();
      expect(nextForReviewer()['eligible'], isFalse);
      expect('${nextForReviewer()['reason']}', contains('running'));
      // While another task runs the request cannot be proposed, and nothing is lost or replaced.
      await expectLater(
        proposeQueued('${a['queue_id']}', busy.id),
        throwsA(anything),
      );
      expect(
        File('${h.config.stateDir}/automation/demo.json').readAsStringSync(),
        before,
        reason: 'a refused proposal changes nothing',
      );
      expect(h.automation.read('demo')['planned'], isNull);
      // The running task finishes and is reviewed: the first request becomes eligible, with its complete text.
      await h.manager.waitFor(busy.id, const Duration(seconds: 30));
      await h.completion(h.manager.get(busy.id)!);
      expect(
        nextForReviewer()['eligible'],
        isFalse,
        reason: 'not before its independent review',
      );
      await h.call('set_review_status', {
        'execution_id': busy.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      expect(
        nextForReviewer()['eligible'],
        isTrue,
        reason: '${nextForReviewer()['reason']}',
      );
      expect(
        nextForReviewer()['text'],
        'Alpha: do exactly this alpha work with every detail.',
      );
      expect(nextForReviewer()['queue_id'], a['queue_id']);
      // FIFO: the second request cannot jump the first.
      await expectLater(
        proposeQueued('${b['queue_id']}', busy.id),
        throwsA(anything),
      );
      // The reviewer proposes the first, using its saved text (no assignment retyped).
      final plan = await proposeQueued('${a['queue_id']}', busy.id);
      expect(
        planned()['proposal_id'],
        plan['proposal_id'] ?? planned()['proposal_id'],
      );
      expect((planned()['queued_request'] as Map)['queue_id'], a['queue_id']);
      final s = h.automation.read('demo');
      final entryA = (s['queue'] as List)
          .cast<Map>()
          .firstWhere((e) => e['queue_id'] == a['queue_id'])
          .cast<String, Object?>();
      expect(
        RequestQueue.linkVerified(s, entryA),
        isTrue,
        reason: 'a verifiable link to the resulting plan',
      );
      final view = h.automation.requests.view('demo');
      expect((view['planned'] as List).single['queue_id'], a['queue_id']);
      expect(waiting(), ['Request bravo']);
      expect(
        h.manager.activeFor('demo'),
        isNull,
        reason: 'planned is not running',
      );
      // It has a proposal now: cancelling is refused and explains why; B is untouched.
      expect(
        () => h.automation.requests.cancel(
          'demo',
          '${a['queue_id']}',
          version: RequestQueue.versionOf(entryA),
          requestId: 'late-cancel',
          caller: owner,
        ),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'm',
            contains('already has a proposal'),
          ),
        ),
      );
      // Exact approval still decides: a wrong version is refused and nothing launches.
      final token = await login();
      final p = planned();
      final wrong = await send(
        path,
        token: token,
        body: {...approveBody(p), 'proposal_version': 'not-the-exact-version'},
      );
      expect(wrong.code, anyOf(409, 400));
      expect(h.manager.activeFor('demo'), isNull);
      final ok = await send(path, token: token, body: approveBody(p));
      expect(ok.code, 200, reason: ok.body);
      final launched =
          h.manager.activeFor('demo') ??
          h.manager.get('${(jsonDecode(ok.body) as Map)['execution_id']}')!;
      await h.manager.waitFor(launched.id, const Duration(seconds: 30));
      await h.completion(h.manager.get(launched.id)!);
      expect(
        h.automation.requests.view('demo')['started'],
        isNotEmpty,
        reason: 'its plan really launched',
      );
      // B stayed waiting; it becomes eligible only after the first request's review, then follows the same path.
      expect(nextForReviewer()['eligible'], isFalse);
      await h.call('set_review_status', {
        'execution_id': launched.id,
        'status': 'reviewed',
        'acceptance_met': true,
      });
      expect(nextForReviewer()['queue_id'], b['queue_id']);
      expect(nextForReviewer()['eligible'], isTrue);
      await proposeQueued('${b['queue_id']}', launched.id);
      expect((planned()['queued_request'] as Map)['queue_id'], b['queue_id']);
      expect(waiting(), isEmpty);
    },
  );

  test(
    'cancellation and promotion race: whichever commits first wins, in both orders',
    () async {
      final root = await completedAndReviewed('Root work');
      final a = add('Alpha one'),
          b = add('Bravo two'),
          c = add('Charlie three');
      // Cancel wins: the proposal is refused and writes nothing.
      h.automation.requests.cancel(
        'demo',
        '${a['queue_id']}',
        version: '${a['version']}',
        requestId: 'cancel-a',
        caller: owner,
      );
      await expectLater(
        proposeQueued('${a['queue_id']}', root.id),
        throwsA(anything),
      );
      expect(h.automation.read('demo')['planned'], isNull);
      // Promotion wins (b is now first): the later cancel is refused and changes nothing.
      await proposeQueued('${b['queue_id']}', root.id);
      expect(
        () => h.automation.requests.cancel(
          'demo',
          '${b['queue_id']}',
          version: '${b['version']}',
          requestId: 'cancel-b',
          caller: owner,
        ),
        throwsA(isA<StateError>()),
      );
      // C is untouched and still cancellable until it has a proposal of its own.
      expect(waiting(), ['Charlie three']);
      final cancelledC = h.automation.requests.cancel(
        'demo',
        '${c['queue_id']}',
        version: '${c['version']}',
        requestId: 'cancel-c',
        caller: owner,
      );
      expect(cancelledC['state'], 'cancelled');
      expect(
        (planned()['queued_request'] as Map)['queue_id'],
        b['queue_id'],
        reason: 'cancelling C did not touch the plan',
      );
    },
  );

  test(
    'withdrawing the plan returns the request to its place; a cancelled request can never be proposed',
    () async {
      final root = await completedAndReviewed('Root work');
      final a = add('Alpha first');
      add('Bravo second');
      final plan = await proposeQueued('${a['queue_id']}', root.id);
      expect(waiting(), ['Bravo second']);
      final token = await login();
      final withdrawn = await send(
        path,
        token: token,
        body: {
          'action': 'withdraw_proposal',
          'proposal_id': planned()['proposal_id'],
          'proposal_version': canonicalSha256(planned()),
          'confirmation': 'withdraw_proposal demo ${planned()['proposal_id']}',
        },
      );
      expect(withdrawn.code, 200, reason: withdrawn.body);
      expect(waiting(), [
        'Alpha first',
        'Bravo second',
      ], reason: 'back in its original place, text unchanged');
      expect(
        h.automation.requests.find('demo', '${a['queue_id']}')['text'],
        contains('with every detail kept'),
      );
      // It can be cancelled now, and then it can never be proposed.
      final fresh =
          (h.automation.requests.view('demo')['waiting'] as List).first as Map;
      h.automation.requests.cancel(
        'demo',
        '${a['queue_id']}',
        version: '${fresh['version']}',
        requestId: 'cancel-again',
        caller: owner,
      );
      await expectLater(
        proposeQueued('${a['queue_id']}', root.id),
        throwsA(anything),
      );
      expect(plan, isNotNull);
    },
  );

  test(
    'correction priority: a review asking for a correction holds the queue; the correction takes the plan slot first',
    () async {
      final root = await completedAndReviewed('Root work', accepted: false);
      final a = add('Alpha waits');
      expect(nextForReviewer()['eligible'], isFalse);
      expect('${nextForReviewer()['reason']}', contains('correction'));
      await expectLater(
        proposeQueued('${a['queue_id']}', root.id),
        throwsA(anything),
      );
      expect(h.automation.read('demo')['planned'], isNull);
      await h.tool('propose_next_assignment', {
        'project': 'demo',
        'follows_execution_id': root.id,
        'continuation_kind': 'correction',
        'correction_reason':
            'The acceptance criteria were not met; fix them exactly.',
        'assignment':
            'Correct the failed acceptance criteria of the root work exactly as the review asks.',
        'objective': 'Correct the root work',
        'acceptance_criteria': 'All acceptance criteria are met.',
      });
      expect(planned()['continuation_kind'], 'correction');
      expect(planned()['queued_request'], isNull);
      expect(waiting(), [
        'Alpha waits',
      ], reason: 'the request kept its place behind the correction');
    },
  );

  test(
    'a failed proposal never loses or starts a request: nothing is written, the text is intact',
    () async {
      final root = await completedAndReviewed('Root work');
      final a = add('Alpha stays');
      final before = File(
        '${h.config.stateDir}/automation/demo.json',
      ).readAsStringSync();
      await expectLater(
        proposeQueued(
          '${a['queue_id']}',
          root.id,
          extra: {'acceptance_criteria': 'x'},
        ),
        throwsA(anything),
      );
      await expectLater(
        proposeQueued(
          '${a['queue_id']}',
          root.id,
          extra: {
            'assignment':
                'A different assignment that omits the saved request text entirely.',
          },
        ),
        throwsA(anything),
      );
      await expectLater(
        proposeQueued('req_not_a_request', root.id),
        throwsA(anything),
      );
      expect(
        File('${h.config.stateDir}/automation/demo.json').readAsStringSync(),
        before,
        reason: 'byte-identical after every refusal',
      );
      expect(waiting(), ['Alpha stays']);
      expect(h.manager.activeFor('demo'), isNull);
      final plan = await proposeQueued('${a['queue_id']}', root.id);
      expect(plan, isNotEmpty);
    },
  );

  test(
    'restart recovery: waiting, planned and started requests survive a Bridge restart exactly; nothing is duplicated',
    () async {
      final root = await completedAndReviewed('Root work');
      final a = add('Alpha before restart'), b = add('Bravo before restart');
      await proposeQueued('${a['queue_id']}', root.id);
      final planId = '${planned()['proposal_id']}';
      await h.restart();
      final s = h.automation.read('demo');
      expect('${(s['planned'] as Map)['proposal_id']}', planId);
      final view = h.automation.requests.view('demo');
      expect((view['planned'] as List).single['queue_id'], a['queue_id']);
      expect((view['planned'] as List).single['link_verified'], isTrue);
      expect(
        [for (final e in view['waiting'] as List) (e as Map)['title']],
        ['Bravo before restart'],
      );
      expect(
        (s['queue'] as List),
        hasLength(2),
        reason: 'no request was lost or duplicated',
      );
      expect(
        h.automation.requests.find('demo', '${b['queue_id']}')['text'],
        contains('every detail kept'),
      );
      // The plan still needs its normal approval: restart granted nothing.
      expect(h.manager.activeFor('demo'), isNull);
      expect(planned()['approval'], {'state': 'pending'});
    },
  );

  test(
    'lost responses after a committed Add, Cancel or Undo: the same operation id is recognized, not repeated',
    () async {
      final token = await login();
      Map req(String id) => {
        'action': 'queue_request',
        'proposal_version': 'new',
        'request_id': id,
        'title': 'Lost answer add',
        'text': 'A request whose answer was lost after it was saved.',
        'confirmation': 'queue_request demo',
      };
      final first =
          jsonDecode(
                (await send(path, token: token, body: req('op-add-0001'))).body,
              )
              as Map;
      final again =
          jsonDecode(
                (await send(path, token: token, body: req('op-add-0001'))).body,
              )
              as Map;
      expect((again['request'] as Map)['unchanged'], isTrue);
      expect((h.automation.read('demo')['queue'] as List), hasLength(1));
      final e = first['request'] as Map;
      final cancelBodyFor = {
        'action': 'queue_cancel',
        'queue_id': e['queue_id'],
        'proposal_version': e['version'],
        'request_id': 'op-cancel-01',
        'confirmation': 'queue_cancel demo ${e['queue_id']}',
      };
      final c1 =
          jsonDecode((await send(path, token: token, body: cancelBodyFor)).body)
              as Map;
      final c2 = await send(path, token: token, body: cancelBodyFor);
      expect(
        c2.code,
        200,
        reason:
            'the same cancel id after a lost answer is recognized, even though the version moved on',
      );
      expect(
        ((jsonDecode(c2.body) as Map)['request'] as Map)['unchanged'],
        isTrue,
      );
      expect(
        ((h.automation.read('demo')['queue'] as List).first as Map)['history'],
        hasLength(2),
      );
      final cancelled = c1['request'] as Map;
      Map restoreBody() => {
        'action': 'queue_restore',
        'queue_id': cancelled['queue_id'],
        'proposal_version': cancelled['version'],
        'request_id': 'op-undo-001',
        'confirmation': 'queue_restore demo ${cancelled['queue_id']}',
      };
      expect((await send(path, token: token, body: restoreBody())).code, 200);
      final u2 = await send(path, token: token, body: restoreBody());
      expect(u2.code, 200);
      expect(
        ((jsonDecode(u2.body) as Map)['request'] as Map)['unchanged'],
        isTrue,
      );
      expect(
        ((h.automation.read('demo')['queue'] as List).first as Map)['history'],
        hasLength(3),
        reason: 'add, cancel, undo: each recorded once',
      );
    },
  );

  test(
    'over the authenticated Monitor API: add, cancel exactly one, undo; unauthorized and wrong requests change nothing',
    () async {
      await busy();
      const path = '/monitor/api/approvals/demo/controls';
      final noSession = await send(
        path,
        body: {
          'action': 'queue_request',
          'proposal_version': 'new',
          'request_id': 'req-http-1',
          'title': 'Via API',
          'text': 'A request typed once in the Monitor.',
          'confirmation': 'queue_request demo',
        },
      );
      expect(noSession.code, 401);
      expect(
        (h.automation.read('demo')['queue'] as List?) ?? const [],
        isEmpty,
      );
      final token = await login();
      Map req(String title, String id) => {
        'action': 'queue_request',
        'proposal_version': 'new',
        'request_id': id,
        'title': title,
        'text': 'The full text of $title, typed once in the Monitor.',
        'confirmation': 'queue_request demo',
      };
      final r1 =
          jsonDecode(
                (await send(
                  path,
                  token: token,
                  body: req('API one', 'req-http-1'),
                )).body,
              )
              as Map;
      final r2 =
          jsonDecode(
                (await send(
                  path,
                  token: token,
                  body: req('API two', 'req-http-2'),
                )).body,
              )
              as Map;
      expect(waiting(), ['API one', 'API two']);
      final bad = await send(
        path,
        token: token,
        body: {
          ...cancelBody(r1['request'] as Map),
          'confirmation': 'queue_cancel demo wrong',
        },
      );
      expect(bad.code, 400);
      final ok = await send(
        path,
        token: token,
        body: cancelBody(r1['request'] as Map),
      );
      expect(ok.code, 200, reason: ok.body);
      expect(waiting(), ['API two']);
      expect(h.manager.activeFor('demo'), isNotNull);
      final stale = await send(
        path,
        token: token,
        body: {
          ...cancelBody(r2['request'] as Map, id: 'cancel-x'),
          'proposal_version': 'old',
        },
      );
      expect(stale.code, 409);
      expect(stale.body, contains('changed since'));
      final cancelled = (jsonDecode(ok.body) as Map)['request'] as Map;
      final undo = await send(
        path,
        token: token,
        body: {
          'action': 'queue_restore',
          'queue_id': cancelled['queue_id'],
          'proposal_version': cancelled['version'],
          'request_id': 'undo-http-1',
          'confirmation': 'queue_restore demo ${cancelled['queue_id']}',
        },
      );
      expect(undo.code, 200, reason: undo.body);
      expect(waiting(), ['API one', 'API two']);
    },
  );
}
