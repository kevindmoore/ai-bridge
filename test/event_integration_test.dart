import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/claude/command.dart';
import 'package:test/test.dart';

import 'support_review.dart';

/// The event-driven path for several projects, observed boundary by
/// boundary against a simulated ChatGPT receiver: subscription (per
/// project), publication, webhook receipt, the event being read, the
/// review decision, and authorized continuation. Project "demo" plays the
/// newly registered project, "other" the established one.
final _secret = 'whsec_${base64.encode(List<int>.generate(32, (i) => i + 1))}';

class _Receiver {
  final events = <Map>[];
  var failEvents = false;

  Future<WebhookResponse> send(
    Uri url,
    Map<String, String> headers,
    List<int> body,
  ) async {
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (j['type'] == 'verification') {
      return (
        status: 200,
        body: jsonEncode({'challenge': j['challenge']}),
        error: null,
      );
    }
    if (failEvents) return (status: 503, body: '', error: null);
    events.add(j);
    return (status: 200, body: '', error: null);
  }
}

void main() {
  late Harness h;
  late _Receiver rx;
  late McpEventSubscriptions subs;
  late McpEventOutbox outbox;

  Matcher refused(String text) => throwsA(
    isA<ToolError>().having((e) => e.message, 'message', contains(text)),
  );

  setUp(() async {
    h = await Harness.create();
    rx = _Receiver();
    subs = McpEventSubscriptions(
      h.config.stateDir,
      projectIds: () => [for (final p in h.config.projects) p.id],
      send: rx.send,
    );
    outbox = McpEventOutbox(
      h.config.stateDir,
      subscriptions: subs,
      lookup: h.manager.get,
      send: rx.send,
      backoff: const [Duration.zero],
    );
    final previous = h.store.onCompleted;
    h.store.onCompleted = (e) {
      previous?.call(e);
      outbox.enqueue(e);
    };
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..mcpSubscriptions = subs
      ..mcpOutbox = outbox
      ..events = h.events;
    h.tools.review!.events = h.events;
  });
  tearDown(() async {
    outbox.dispose();
    await h.shutdown();
    h.dispose();
  });

  Future<void> subscribe(String project) async {
    await subs.subscribe('principal-1', {
      'name': executionCompleted,
      'arguments': {'project_id': project},
      'delivery': {
        'mode': 'webhook',
        'url': 'https://receiver.example.com/cb/$project',
        'secret': _secret,
      },
      'cursor': null,
    });
  }

  Future<Execution> run(String project, String text, {String? follows}) async {
    final out = await h.tools.runOwnerTask({
      'project': project,
      'objective': 'Test objective',
      'acceptance_criteria': 'Test acceptance criteria',
      'shown_to_user': true,
      'assignment': '$text (routine test assignment)',
      'follows_execution_id': ?follows,
    });
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    final e = h.manager.get(id)!;
    await h.completion(e);
    // Let the outbox finish its (asynchronous) delivery.
    for (var i = 0; i < 100; i++) {
      final r = outbox.read(eventIdFor(e.id));
      final d = ((r?['deliveries'] as Map?) ?? const {}).values;
      if (r != null && d.every((x) => (x as Map)['state'] != 'pending')) break;
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    return e;
  }

  Map<String, Object?> integration(String project) =>
      (jsonDecode(jsonEncode(h.monitor.overview()))['projects'] as List)
          .cast<Map>()
          .firstWhere((p) => p['id'] == project)['integration']
          .cast<String, Object?>();

  Object? token(Map<String, Object?> p) =>
      (p['review_coordination'] as Map?)?['review_token'];

  test('the configured model and effort reach every launch', () {
    final cfg = BridgeConfig.fromJson({
      'port': 0,
      'state_dir': h.tp.stateDir,
      'auth': {'mode': 'oauth'},
      'claude': {'executable': 'claude'},
      'projects': [
        {
          'id': 'v4-like',
          'path': h.tp.projectDir,
          'claude': {'model': 'claude-sonnet-5-5', 'effort': 'medium'},
        },
        {'id': 'v3-like', 'path': h.tp2.projectDir},
      ],
    });
    final a = buildClaudeArgs(cfg.project('v4-like')!, executionId: 'x');
    expect(a, containsAllInOrder(['--model', 'claude-sonnet-5-5']));
    expect(a, containsAllInOrder(['--effort', 'medium']));
    final b = buildClaudeArgs(cfg.project('v3-like')!, executionId: 'x');
    expect(b, isNot(contains('--model')));
  });

  group('MCP Events are subscribed per project', () {
    test('a project without a subscription is reported as not configured, '
        'publishes nothing to another project\'s subscriber and is '
        'never shown as healthy', () async {
      await subscribe('other');
      final d = await run('demo', 'newly registered project work');
      expect(integration('demo')['subscription'], 'not_configured');
      expect(integration('demo')['last_delivery'], isNull);
      expect(rx.events, isEmpty, reason: "other's subscriber got demo's event");
      // The event exists locally (published) but was targeted at nobody.
      final rec = outbox.read(eventIdFor(d.id))!;
      expect((rec['deliveries'] as Map), isEmpty);
      expect(
        integration('demo')['last_event'],
        containsPair('subscriptions_targeted', 0),
      );
    });

    test('subscribing reports "subscribed" only; receipt is shown after a '
        'real delivery, routed by project, never replayed backwards', () async {
      final before = await run('demo', 'before the subscription');
      await subscribe('demo');
      var i = integration('demo');
      expect(i['subscription'], 'subscribed');
      expect(i['last_delivery'], isNull, reason: 'nothing delivered yet');
      expect(
        rx.events,
        isEmpty,
        reason: 'an earlier completion is not replayed',
      );
      final after = await run('demo', 'after the subscription');
      expect(rx.events, hasLength(1));
      final data = (rx.events.single['data'] as Map);
      expect(data['project_id'], 'demo');
      expect(data['execution_id'], after.id);
      expect(data['execution_id'], isNot(before.id));
      i = integration('demo');
      expect((i['last_delivery'] as Map)['http_status'], 200);
      expect(
        i['last_acknowledged_at'],
        isNull,
        reason: 'receipt is not a read',
      );
      // Another project's state is untouched.
      expect(integration('other')['subscription'], 'not_configured');
    });

    test(
      'a failing receiver is a visible delivery failure, never a success',
      () async {
        await subscribe('demo');
        rx.failEvents = true;
        await run('demo', 'delivery will fail');
        final i = integration('demo');
        expect(i['last_delivery'], isNull);
        expect(rx.events, isEmpty);
        expect('${i['last_delivery_error']}', contains('503'));
        final f = i['last_failure'] as Map;
        expect(f['http_status'], 503);
        expect(f['state'], anyOf('pending', 'failed'));
      },
    );
  });

  group('delivery, review and continuation (one project end to end)', () {
    test('event -> read -> pending handoff -> evidence -> one review -> '
        'Monitor and continuation', () async {
      h.autonomy.enable('demo', by: 'test');
      await subscribe('demo');
      final e = await run('demo', 'Edit the file. MODE=edit');
      expect(rx.events.single['data']['execution_id'], e.id);
      // ChatGPT reads the event (acknowledgement is its own boundary).
      final ev = await h.tool('get_completion_event', {
        'project': 'demo',
        'event_id': eventIdFor(e.id),
      });
      expect((ev['event'] as Map)['duplicate'], isFalse);
      expect(integration('demo')['last_acknowledged_at'], isNotNull);
      // The event path claims the review and gets a fenced token.
      final pending = await h.tool('get_pending_handoff', {
        'project': 'demo',
        'source': 'mcp_event',
      });
      expect(pending['action'], 'review');
      expect(token(pending), isNotNull);
      // Independent evidence: the actual change and test facts.
      final evidence = await h.tool('get_review_evidence', {
        'project': 'demo',
        'execution_id': e.id,
      });
      expect(jsonEncode(evidence), contains('lib.txt'));
      // One decision, recorded once; a repeat is not a second review.
      Future<ToolOutput> decide() => h.call('set_review_status', {
        'project': 'demo',
        'execution_id': e.id,
        'status': 'reviewed',
        'acceptance_met': true,
        'review_token': token(pending),
      });
      await decide();
      final firstAt = (h.store.read(e)!['review'] as Map)['at'];
      // The repeat is refused as stale (or unchanged), never a second review.
      await expectLater(decide(), refused('no longer valid'));
      expect((h.store.read(e)!['review'] as Map)['at'], firstAt);
      final i = integration('demo');
      expect((i['last_review'] as Map)['status'], 'reviewed');
      expect((i['last_review'] as Map)['acceptance_met'], isTrue);
      expect(
        (i['continuation'] as Map)['state'],
        anyOf('authorized', 'not_proposed', 'proposed', 'ready'),
      );
    });
  });

  group('autonomous continuation rules', () {
    Future<void> accept(Execution e) => h.call('set_review_status', {
      'project': 'demo',
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': true,
    });

    Future<void> propose(String text) => h.call('propose_next_assignment', {
      'project': 'demo',
      'assignment': text,
      'objective': 'Next objective',
      'acceptance_criteria': 'Next acceptance criteria',
    });

    List<Execution> successors(Execution e) => [
      for (final x in h.manager.recent('demo', limit: 50))
        if (x.followsExecutionId == e.id) x,
    ];

    test('an accepted execution authorizes exactly one successor; a '
        'duplicate event or request creates no second', () async {
      h.autonomy.enable('demo', by: 'test');
      final e = await run('demo', 'first cycle');
      await accept(e);
      const plan = 'Planned next cycle: extend the parser tests (routine).';
      await propose(plan);
      final s = await h.call('run_claude_task', {
        'project': 'demo',
        'assignment': plan,
        'follows_execution_id': e.id,
      });
      expect(successors(e), hasLength(1));
      await h.manager.waitFor(
        s.structured['execution_id'] as String,
        const Duration(seconds: 30),
      );
      final again = await h.call('run_claude_task', {
        'project': 'demo',
        'assignment': plan,
        'follows_execution_id': e.id,
      });
      expect(again.structured['already_started'], isTrue);
      await outbox.enqueue(e);
      await outbox.enqueue(e);
      expect(successors(e), hasLength(1));
    });

    test('a failed or needs-correction review starts no ordinary successor; '
        'a correction needs a recorded review and its reason', () async {
      h.autonomy.enable('demo', by: 'test');
      final e = await run('demo', 'work that will be rejected');
      // Unreviewed: a correction is refused outright.
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'demo',
          'assignment': 'Correct the earlier work now please.',
          'follows_execution_id': e.id,
          'continuation_kind': 'correction',
          'correction_reason': 'The earlier cycle left a failing check.',
        }),
        throwsA(isA<ToolError>()),
        reason: 'unreviewed correction',
      );
      await h.call('set_review_status', {
        'project': 'demo',
        'execution_id': e.id,
        'status': 'needs_correction',
        'acceptance_met': false,
        'open_issues': ['a check still fails'],
      });
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'demo',
          'assignment': 'Ordinary next cycle that must be refused.',
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
        reason: 'ordinary successor after needs_correction',
      );
      expect(successors(e), isEmpty);
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'demo',
          'assignment': 'Correction without a stated reason.',
          'follows_execution_id': e.id,
          'continuation_kind': 'correction',
        }),
        refused('correction_reason'),
      );
    });

    test('paused: the active task finishes, no successor starts, and Resume '
        'neither launches nor invents an assignment', () async {
      h.autonomy.enable('demo', by: 'test');
      final e = await run('demo', 'accepted before the pause');
      await accept(e);
      await propose('Planned next cycle: extend the parser tests (routine).');
      h.automation.pause('demo', by: 'test');
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'demo',
          'assignment':
              'Planned next cycle: extend the parser tests (routine).',
          'follows_execution_id': e.id,
        }),
        throwsA(isA<ToolError>()),
      );
      expect(successors(e), isEmpty);
      await h.automation.resume(
        'demo',
        by: 'test',
        userRequest: 'Resume after the pause.',
      );
      expect(successors(e), isEmpty, reason: 'Resume launches nothing');
      expect(h.manager.activeFor('demo'), isNull);
    });

    test('a stopped project starts nothing; stopping one project leaves the '
        'others running', () async {
      await h.automation.stop('other', by: 'test');
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'other',
          'assignment': 'This must be refused while stopped.',
        }),
        throwsA(isA<ToolError>()),
      );
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(
        (await run('demo', 'unaffected project')).state,
        ExecutionState.completed,
      );
    });

    test('an owner-cancelled execution never restarts by itself', () async {
      final out = await h.call('run_claude_task', {
        'project': 'demo',
        'assignment': 'Long task that the owner cancels. MODE=sleep please.',
      });
      final id = out.structured['execution_id'] as String;
      for (var i = 0; i < 200 && h.manager.get(id)!.pid == null; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      await h.call('stop_claude_task', {'project': 'demo', 'execution_id': id});
      await h.manager.waitFor(id, const Duration(seconds: 30));
      await h.automation.stop('demo', by: 'test');
      await h.automation.resume(
        'demo',
        by: 'test',
        userRequest: 'Resume after the cancellation.',
      );
      await expectLater(
        () => h.call('run_claude_task', {
          'project': 'demo',
          'assignment': 'Long task that the owner cancels. MODE=sleep please.',
        }),
        refused('cancelled'),
      );
      expect(h.manager.activeFor('demo'), isNull);
    });
  });

  group('isolation between projects', () {
    test(
      'events, successors, tokens and automation never cross projects',
      () async {
        final v3 = await run('other', 'established project work');
        final v4 = await run('demo', 'new project work');
        // A V3 execution cannot authorize a V4 successor.
        await expectLater(
          () => h.call('run_claude_task', {
            'project': 'demo',
            'assignment': 'Successor of the other project (must fail).',
            'follows_execution_id': v3.id,
          }),
          refused('belongs to project'),
        );
        // V4's event cannot be read or reviewed as V3's.
        await expectLater(
          () => h.call('get_completion_event', {
            'project': 'other',
            'event_id': eventIdFor(v4.id),
          }),
          refused('belongs to project'),
        );
        await expectLater(
          () => h.call('set_review_status', {
            'project': 'other',
            'execution_id': v4.id,
            'status': 'reviewed',
            'acceptance_met': true,
          }),
          refused('belongs to project'),
        );
        // Stopping V3 does not disable V4; a historical V3 event cannot
        // restart V3 (it is finished work, not an assignment).
        await h.automation.stop('other', by: 'test');
        expect(h.automation.stateOf('demo'), 'enabled');
        await outbox.enqueue(v3);
        expect(h.manager.activeFor('other'), isNull);
        expect(h.manager.recent('other'), hasLength(1));
      },
    );
  });

  test(
    'state survives a restart: events, reviews and automation per project',
    () async {
      await subscribe('demo');
      final e = await run('demo', 'before restart');
      await h.automation.stop('other', by: 'test');
      await h.restart();
      expect(h.automation.stateOf('other'), 'stopped');
      expect(h.automation.stateOf('demo'), 'enabled');
      expect(
        File('${h.config.stateDir}/mcp_events/subscriptions.json').existsSync(),
        isTrue,
      );
      expect(outbox.read(eventIdFor(e.id)), isNotNull);
      expect(h.store.read(h.manager.get(e.id)!), isNotNull);
    },
  );

  group('missed completion (no subscription when it finished)', () {
    Future<String?> reconcile(String project) => reconcileMissedCompletion(
      project,
      executions: h.manager,
      completions: h.store,
      outbox: outbox,
    );
    Map<String, Object?> health(String project) =>
        (integration(project)['health'] as Map).cast<String, Object?>();

    test('is visible as not delivered, with the action to take', () async {
      await subscribe('other'); // another project's subscription only
      final e = await run('demo', 'Change something small please.');
      expect(rx.events, isEmpty);
      // The persisted fact behind "channel: none": an event record that
      // targeted no subscription.
      expect((outbox.read(eventIdFor(e.id))!['deliveries'] as Map), isEmpty);
      final hl = health('demo');
      expect(hl['event_id'], eventIdFor(e.id));
      expect(hl['publication'], 'published');
      expect(hl['delivery'], 'no_subscription');
      expect(hl['review'], 'not_reviewed');
      expect(hl['read_by_chatgpt_at'], isNull);
      expect(hl['owner_report'], 'not_reported');
      expect(hl['needs_owner_action'], isTrue);
      expect(hl['recommended_action'], contains('project_id demo'));
      // The other project is unaffected.
      expect(integration('other')['subscription'], 'subscribed');
    });

    test('is offered once, under its original id, when the subscription '
        'starts', () async {
      final e = await run('demo', 'Change something small please.');
      subs.onActivated = (p) => reconcile(p);
      await subscribe('demo');
      for (var i = 0; i < 100 && rx.events.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(rx.events, hasLength(1));
      expect(
        (rx.events.single['data'] as Map)['execution_id'],
        e.id,
        reason: 'the original execution, not a new one',
      );
      expect(rx.events.single['eventId'], eventIdFor(e.id));
      // A refresh and a second pass add nothing.
      await subscribe('demo');
      expect(await reconcile('demo'), isNull);
      expect(rx.events, hasLength(1));
      // Receipt is not a review: nothing was decided or started.
      final hl = health('demo');
      expect(hl['delivery'], 'receipt_confirmed');
      expect(hl['review'], 'not_reviewed');
      expect(hl['needs_owner_action'], isFalse);
      expect(h.manager.recent('demo', limit: 10), hasLength(1));
    });

    test(
      'never offers a reviewed, superseded or other project\'s run',
      () async {
        final e = await run('demo', 'Change something small please.');
        await h.call('set_review_status', {
          'project': 'demo',
          'execution_id': e.id,
          'status': 'reviewed',
          'acceptance_met': true,
        });
        await subscribe('demo');
        expect(await reconcile('demo'), isNull, reason: 'already reviewed');
        expect(rx.events, isEmpty);
        // A project that never ran anything has nothing to offer, and another
        // project's completion is never sent to this one's subscription.
        await subscribe('other');
        expect(await reconcile('other'), isNull);
        expect(rx.events, isEmpty);
      },
    );

    test('a not_sent entry is retried once the subscription is active, '
        'a successor or owner report suppresses the offer', () async {
      final e = await run('demo', 'Change something small please.');
      await subscribe('demo');
      final subId = subs.all().single['id'];
      // The earlier attempt never reached the endpoint.
      final r = outbox.read(eventIdFor(e.id))!;
      File(
        '${h.config.stateDir}/mcp_events/deliveries/${eventIdFor(e.id)}.json',
      ).writeAsStringSync(
        jsonEncode({
          ...r,
          'deliveries': {
            subId: {'state': 'not_sent', 'reason': 'subscription expired'},
          },
        }),
      );
      expect(health('demo')['delivery'], 'not_sent');
      expect(await reconcile('demo'), eventIdFor(e.id));
      expect(rx.events, hasLength(1));
      expect(await reconcile('demo'), isNull);
      expect(rx.events, hasLength(1));
      // Two concurrent passes send one event.
      final e2 = await run('demo', 'Another small change please.');
      expect(rx.events, hasLength(2), reason: 'normal path, once');
      await Future.wait([reconcile('demo'), reconcile('demo')]);
      expect(rx.events, hasLength(2));
      expect(e2.id, isNot(e.id));
    });

    test('an owner report ends the need for action', () async {
      final e = await run('demo', 'Change something small please.');
      expect(health('demo')['needs_owner_action'], isTrue);
      h.store.recordOwnerReport(e, {'at': DateTime.now().toIso8601String()});
      expect(health('demo')['needs_owner_action'], isFalse);
      expect(health('demo')['recommended_action'], isNull);
      await subscribe('demo');
      expect(await reconcile('demo'), isNull);
      expect(rx.events, isEmpty);
    });

    test('a failing endpoint is shown as failed, not as delivered', () async {
      await subscribe('demo');
      rx.failEvents = true;
      await run('demo', 'Change something small please.');
      final hl = health('demo');
      expect(hl['delivery'], 'failed');
      expect(hl['needs_owner_action'], isTrue);
      expect(hl['recommended_action'], contains('get_pending_handoff'));
    });
  });
}
