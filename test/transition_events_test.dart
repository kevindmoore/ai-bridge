import 'dart:convert';
import 'dart:io';

import 'package:ai_bridge/bridge.dart';
import 'package:ai_bridge/src/review/transition_events.dart';
import 'package:test/test.dart';

import 'support_review.dart';
import 'support.dart';

const _chatgpt = {
  'authenticated': true,
  'principal': 'oauth-client-owner',
  'oauth_client': 'chatgpt-test',
  'channel': 'chatgpt',
  'access': 'remote',
};
final _secret = 'whsec_${base64.encode(List<int>.generate(32, (i) => i + 1))}';

class _Receiver {
  final events = <Map>[];
  var failFor = 0;
  Future<WebhookResponse> send(Uri url, Map<String, String> headers, List<int> body) async {
    final j = jsonDecode(utf8.decode(body)) as Map;
    if (j['type'] == 'verification') return (status: 200, body: jsonEncode({'challenge': j['challenge']}), error: null);
    if (failFor > 0) {
      failFor--;
      return (status: 503, body: '', error: null);
    }
    events.add({...j, '_sub': headers['X-MCP-Subscription-Id']});
    return (status: 200, body: '', error: null);
  }

  List<Map> named(String n) => [for (final e in events) if (e['name'] == n) e];
  Map data(Map e) => (e['data'] as Map);
}

/// `owner.decision_recorded` and `work.started`: published once, after the durable transition, with exact ids, never
/// for an approval that did not start work, never replayed, and never claiming that ChatGPT received a message.
void main() {
  late Harness h;
  late _Receiver rx;
  late McpEventSubscriptions subs;
  late McpEventOutbox outbox;
  late TransitionEvents te;
  late OwnerDecisionCenter center;
  late BridgeHttpServer server;
  late HttpClient client;
  var holdAfterAdmission = false;

  const backoff = [Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20), Duration(milliseconds: 20)];
  McpEventOutbox newOutbox() => McpEventOutbox(h.config.stateDir, subscriptions: subs, lookup: h.manager.get, send: rx.send, backoff: backoff);

  Future<void> subscribe(String principal, String name, String url) => subs.subscribe(principal, {
    'name': name,
    'arguments': {'project_id': 'demo'},
    'delivery': {'mode': 'webhook', 'url': url, 'secret': _secret},
    'cursor': null,
  });

  setUp(() async {
    holdAfterAdmission = false;
    h = await Harness.create();
    rx = _Receiver();
    subs = McpEventSubscriptions(h.config.stateDir, projectIds: () => ['demo', 'other'], send: rx.send);
    outbox = newOutbox();
    center = OwnerDecisionCenter(h.decisions, approvalCenterUrl: 'http://127.0.0.1:8787/monitor#approvals');
    te = TransitionEvents(automation: h.automation, outbox: outbox, center: center, debounce: const Duration(milliseconds: 20));
    h.monitor
      ..automation = h.automation
      ..completions = h.store
      ..approvals = center
      ..mcpSubscriptions = subs
      ..mcpOutbox = outbox
      ..transitionEvents = te;
    server = BridgeHttpServer(config: h.config, mcp: McpProtocol(h.tools));
    server.monitor = MonitorRoutes(
      service: h.monitor,
      webRoot: monitorWebRoot,
      port: () => server.port,
      allowLaunch: true,
      launch: (project, args) async {
        final out = await h.tools.runOwnerTask({...args, 'project': project});
        if (holdAfterAdmission) h.manager.launchGate = (_) => 'Fixture holds before spawn';
        return out.structured;
      },
    );
    await server.start();
    client = HttpClient();
    for (final name in allEventNames) {
      await subscribe('principal-1', name, 'https://receiver.example.com/cb/demo');
    }
    // The first scan records the baseline; everything after it is an event.
    await te.reconcile('demo');
    te.listen();
  });
  tearDown(() async {
    te.dispose();
    outbox.dispose();
    client.close(force: true);
    await server.close();
    await h.shutdown();
    h.dispose();
  });

  /// Starts that followed an approved proposal (fixture root runs are manual starts and are events too).
  List<Map> startsFor(Object? proposalId) => [for (final e in rx.named(workStarted)) if (rx.data(e)['proposal_id'] == proposalId) e];

  Future<void> until(bool Function() ok, {int ms = 10000}) async {
    for (var i = 0; i < ms ~/ 25 && !ok(); i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  Future<void> settle() async {
    await te.reconcile('demo');
    for (var i = 0; i < 30; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 25));
    }
  }

  Future<(int, Map)> send(Map body) async {
    final req = await client.postUrl(Uri.parse('http://127.0.0.1:${server.port}/monitor/api/approvals/demo/controls'));
    req.headers.contentType = ContentType.json;
    req.headers.set('X-Bridge-Monitor-Action', 'decision');
    req.write(jsonEncode(body));
    final res = await req.close();
    return (res.statusCode, jsonDecode(await res.transform(utf8.decoder).join()) as Map);
  }

  Future<Map> proposal() async {
    final e = await h.run('Independent reviewed fixture root');
    await h.completion(e);
    await h.call('set_review_status', {'execution_id': e.id, 'status': 'reviewed', 'acceptance_met': true});
    return h.tool('propose_next_assignment', {
      'project': 'demo',
      'follows_execution_id': e.id,
      'assignment': 'Run exactly the frozen local diagnostic fixture and preserve its evidence.',
      'objective': 'Frozen diagnostic evaluation',
      'acceptance_criteria': 'Exact prepared identity and two planned inferences, no protected operations.',
      'starts_automatically': false,
    });
  }

  Future<String> raiseDecision(Execution e) async {
    final raised = await h.tool('set_review_status', {
      'execution_id': e.id,
      'status': 'reviewed',
      'acceptance_met': false,
      'note': 'Independent review: engineering satisfactory; the route needs the owner.',
      'user_decision_required': true,
      'decision_kind': 'judgment',
      'decision_operation': 'Permit a bounded read-only recovery, or defer.',
      'decision_summary': {
        'title': 'Choose the evidence route',
        'explanation': 'The originals are outside the project.',
        'evidence': ['The supported reader refuses them.'],
        'options': [
          {'id': 'scoped', 'title': 'Permit bounded recovery', 'description': 'Read two locations.', 'button_label': 'Permit', 'consequence': 'Read only.', 'authorizes': 'Technical direction only.'},
          {'id': 'defer', 'title': 'Defer', 'description': 'Defer.', 'button_label': 'Defer', 'consequence': 'No recovery.', 'authorizes': ''},
        ],
        'recommendation': {'text': 'Permit once.', 'option_id': 'scoped'},
        'blocked': 'External reads.',
        'may_continue': 'Routine fixes continue.',
      },
    });
    return raised['decision_id'] as String;
  }

  Future<Execution> completeRun() async {
    final e = await h.run('Routine work. MODE=reject_experiment');
    await h.completion(e);
    return e;
  }

  test('schema: both events are listed with strict required fields; every existing event is still listed and accepted', () async {
    final defs = eventDefinitions(['demo']);
    expect(defs.map((d) => d['name']), containsAll(['execution.completed', 'owner.decision_required', 'work.blocked', 'work.failed', 'automation.stopped', 'work.ended', 'owner.decision_recorded', 'work.started']));
    for (final n in [ownerDecisionRecorded, workStarted]) {
      final d = defs.firstWhere((d) => d['name'] == n);
      expect(d['delivery'], ['webhook']);
      expect(((d['inputSchema'] as Map)['required'] as List), ['project_id']);
      expect((d['description'] as String), contains('not that ChatGPT ran the automation'));
      expect(((d['payloadSchema'] as Map)['required'] as List), containsAll(['event_id', 'sequence', 'delivery']));
    }
    expect(((defs.firstWhere((d) => d['name'] == workStarted)['payloadSchema'] as Map)['required'] as List), containsAll(['execution_id', 'started_at', 'authority', 'running']));
    expect(((defs.firstWhere((d) => d['name'] == ownerDecisionRecorded)['payloadSchema'] as Map)['required'] as List), containsAll(['choice', 'recorded_by', 'resulting_state', 'work']));
    await expectLater(subscribe('principal-9', 'work.everything', 'https://receiver.example.com/x'), throwsA(isA<McpProtocolError>()));
    // The Monitor's subscription registry offers the same event names.
    final reg = SubscriptionRegistry(h.config.stateDir, subscriptions: subs, outbox: outbox, projectIds: () => ['demo']);
    expect(((reg.list()['event_types'] as List).map((e) => (e as Map)['name'])), containsAll(allEventNames));
  });

  test('Monitor approval: one decision event, then one start event; exact ids; approval is authorization, not a start', () async {
    final p = await proposal();
    final id = p['proposal_id'];
    final first = await send({'action': 'approve_proposal', 'proposal_id': id, 'confirmation': 'approve_proposal demo $id'});
    expect(first.$1, 200);
    final executionId = first.$2['execution_id'] as String;
    await until(() => startsFor(id).isNotEmpty && rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final recorded = rx.named(ownerDecisionRecorded);
    final started = startsFor(id);
    expect(recorded, hasLength(1));
    expect(started, hasLength(1));
    final r = rx.data(recorded.single);
    expect(r['proposal'], containsPair('id', id));
    expect(r['choice'], containsPair('outcome', 'approve'));
    expect(r['resulting_state'], 'approved');
    expect((r['recorded_by'] as Map)['identity'], isNotNull);
    expect((r['work'] as Map)['authorized'], isTrue);
    expect(r['delivery'], containsPair('chatgpt_receipt', 'not_observable'));
    expect(r['instructions'], contains('not proof that work started'));
    final s = rx.data(started.single);
    expect(s['execution_id'], executionId);
    expect(s['proposal_id'], id);
    expect(s['predecessor_execution_id'], p['follows_execution_id']);
    expect(s['objective'], 'Frozen diagnostic evaluation');
    expect((s['authority'] as Map)['basis'], 'an exact owner-approved proposal');
    expect((s['authority'] as Map)['proposal_approval'], containsPair('state', 'approved'));
    expect(s['started_at'], isNotNull);
    expect(rx.data(recorded.single)['event_id'], isNot(s['event_id']));
    expect(rx.data(recorded.single)['sequence'], lessThan(s['sequence'] as int), reason: 'the decision was committed before the start');
    // A repeated approval and a scan change nothing.
    await send({'action': 'approve_proposal', 'proposal_id': id, 'confirmation': 'approve_proposal demo $id'});
    await settle();
    expect(rx.named(ownerDecisionRecorded), hasLength(1));
    expect(startsFor(id), hasLength(1));
  });

  test('approval saved but execution not started: only owner.decision_recorded is published, and it says work did not start', () async {
    holdAfterAdmission = true;
    final p = await proposal();
    final id = p['proposal_id'];
    final res = await send({'action': 'approve_proposal', 'proposal_id': id, 'confirmation': 'approve_proposal demo $id'});
    expect(res.$1, 200);
    await until(() => rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    expect(rx.named(ownerDecisionRecorded), hasLength(1));
    final work = rx.data(rx.named(ownerDecisionRecorded).single)['work'] as Map;
    expect(work['authorized'], isTrue);
    expect(work['execution_started'], isFalse);
    expect(startsFor(id), isEmpty, reason: 'a queued or held assignment is not a start');
    expect(te.facts('demo').where((f) => f['name'] == workStarted && f['proposal_id'] == id), isEmpty);
  });

  test('rejecting a proposal publishes one decision event and starts nothing', () async {
    final p = await proposal();
    final id = p['proposal_id'];
    await settle();
    final startsBefore = rx.named(workStarted).length;
    final res = await send({'action': 'reject_proposal', 'proposal_id': id, 'confirmation': 'reject_proposal demo $id'});
    expect(res.$1, 200);
    await until(() => rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final r = rx.data(rx.named(ownerDecisionRecorded).single);
    expect(r['choice'], containsPair('outcome', 'reject'));
    expect(r['resulting_state'], 'rejected');
    expect((r['work'] as Map)['authorized'], isFalse);
    expect(rx.named(workStarted).length, startsBefore, reason: 'nothing started because of a rejection');
  });

  test('owner decisions through the Monitor and through the chat tool: choose and defer, distinct events with exact id and version', () async {
    final first = await completeRun();
    final id = await raiseDecision(first);
    final offered = center.get('demo', id)!;
    final choose = (offered['actions'] as List).cast<Map>().firstWhere((a) => a['option'] == 'scoped');
    center.submit('demo', id, outcome: 'choose', option: 'scoped', expectedVersion: offered['version'] as String, userRequest: 'Confirmed in the Monitor: permit.', caller: const {'channel': 'monitor', 'authenticated': true, 'access': 'local'}, source: 'monitor', confirmation: choose['confirmation'] as String);
    await until(() => rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final a = rx.data(rx.named(ownerDecisionRecorded).single);
    expect((a['decision'] as Map)['id'], id);
    expect((a['decision'] as Map)['version'], offered['version']);
    expect(a['choice'], containsPair('option', 'scoped'));
    expect((a['recorded_by'] as Map)['source'], 'monitor');

    // A second decision, recorded through ChatGPT's tool with a deferral.
    final second = await completeRun();
    final id2 = await raiseDecision(second);
    final offered2 = center.get('demo', id2)!;
    await h.tools.call('submit_owner_decision', {'project': 'demo', 'decision_id': id2, 'outcome': 'choose', 'option': 'defer', 'expected_version': offered2['version'], 'user_request': 'I choose to defer this one for now.', 'request_id': 'req-defer-1'}, caller: _chatgpt);
    await until(() => rx.named(ownerDecisionRecorded).length == 2);
    await settle();
    final events = rx.named(ownerDecisionRecorded);
    expect(events, hasLength(2));
    final b = rx.data(events.last);
    expect((b['decision'] as Map)['id'], id2);
    expect(b['choice'], containsPair('option', 'defer'));
    expect((b['recorded_by'] as Map)['source'], 'chatgpt');
    expect((b['recorded_by'] as Map)['request_id'], 'req-defer-1');
    expect(rx.data(events.first)['event_id'], isNot(b['event_id']));
    // The same tool request repeated is recorded once and publishes once.
    await h.tools.call('submit_owner_decision', {'project': 'demo', 'decision_id': id2, 'outcome': 'choose', 'option': 'defer', 'expected_version': offered2['version'], 'user_request': 'I choose to defer this one for now.', 'request_id': 'req-defer-1'}, caller: _chatgpt);
    await settle();
    expect(rx.named(ownerDecisionRecorded), hasLength(2));
  });

  test('autonomous start: work.started names the authorization; a queued manual-free launch publishes nothing extra', () async {
    h.autonomy.enable('demo', by: 'test');
    final out = await h.call('run_claude_task', {'assignment': 'First autonomous cycle, routine.'});
    final id = out.structured['execution_id'] as String;
    await h.manager.waitFor(id, const Duration(seconds: 30));
    await h.completion(h.manager.get(id)!);
    await until(() => rx.named(workStarted).isNotEmpty);
    await settle();
    final first = rx.named(workStarted);
    expect(first, hasLength(1));
    expect(rx.data(first.single)['execution_id'], id);
    expect(((rx.data(first.single)['authority']) as Map)['launch_authority'], 'autonomous');
    expect(rx.data(first.single)['proposal_id'], isNull);
    await h.call('set_review_status', {'execution_id': id, 'status': 'reviewed', 'acceptance_met': true, 'architecture_concerns': false});
    final next = await h.call('run_claude_task', {'assignment': 'Second autonomous cycle after acceptance.', 'follows_execution_id': id});
    final nextId = next.structured['execution_id'] as String;
    await h.manager.waitFor(nextId, const Duration(seconds: 30));
    await until(() => rx.named(workStarted).length == 2);
    await settle();
    final second = rx.named(workStarted).last;
    expect(rx.data(second)['execution_id'], nextId);
    expect(rx.data(second)['predecessor_execution_id'], id);
    expect(rx.named(workStarted), hasLength(2));
  });

  test('replay and restart: a new instance over the same state sends nothing again, and history before the first scan is never published', () async {
    final p = await proposal();
    final id = p['proposal_id'];
    await send({'action': 'approve_proposal', 'proposal_id': id, 'confirmation': 'approve_proposal demo $id'});
    await until(() => startsFor(id).isNotEmpty && rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final before = rx.events.length;
    final ids = {for (final e in rx.events) rx.data(e)['event_id']};
    // Restart: fresh outbox and fresh scanner over the same durable state.
    te.dispose();
    outbox.dispose();
    outbox = newOutbox()..start();
    te = TransitionEvents(automation: h.automation, outbox: outbox, center: center, debounce: const Duration(milliseconds: 20));
    await te.reconcileAll();
    await te.reconcileAll();
    await settle();
    expect(rx.events.length, before, reason: 'a restart replays nothing');
    expect({for (final e in rx.events) rx.data(e)['event_id']}, ids);

    // A project whose first scan comes after the history existed publishes none of it.
    expect(te.facts('demo'), isNotEmpty, reason: 'there is history');
    final stateless = rx.events.length;
    final late = TransitionEvents(automation: h.automation, outbox: outbox, center: center);
    // Same ledger: nothing new. A scanner with an empty ledger would set its baseline now; verify via the ledger file.
    await late.reconcile('demo');
    expect(rx.events.length, stateless);
    final ledger = jsonDecode(File('${h.config.stateDir}/transition_events/demo.json').readAsStringSync()) as Map;
    expect(ledger['baseline_at'], isNotNull);
    expect((ledger['entries'] as Map).values.every((e) => (e as Map)['offered_at'] != null), isTrue);
  });

  test('first scan of a project with existing history publishes none of it', () async {
    final e = await completeRun();
    final id = await raiseDecision(e);
    final offered = center.get('demo', id)!;
    final choose = (offered['actions'] as List).cast<Map>().firstWhere((a) => a['option'] == 'defer');
    center.submit('demo', id, outcome: 'choose', option: 'defer', expectedVersion: offered['version'] as String, userRequest: 'Confirmed earlier: defer.', caller: const {'channel': 'monitor', 'authenticated': true, 'access': 'local'}, source: 'monitor', confirmation: choose['confirmation'] as String);
    // A new scanner state directory stand-in: remove the ledger so the next scan is a first scan.
    File('${h.config.stateDir}/transition_events/demo.json').deleteSync();
    final count = rx.events.length;
    await te.reconcile('demo');
    await settle();
    expect(rx.events.length, count, reason: 'history recorded before the baseline is not an event');
    expect(te.facts('demo').where((f) => f['name'] == ownerDecisionRecorded), isNotEmpty);
  });

  test('webhook retry: a callback that fails then accepts receives the same event id once', () async {
    final e = await completeRun();
    final id = await raiseDecision(e);
    await settle();
    final offered = center.get('demo', id)!;
    final choose = (offered['actions'] as List).cast<Map>().firstWhere((a) => a['option'] == 'defer');
    rx.failFor = 2;
    center.submit('demo', id, outcome: 'choose', option: 'defer', expectedVersion: offered['version'] as String, userRequest: 'Confirmed: defer.', caller: const {'channel': 'monitor', 'authenticated': true, 'access': 'local'}, source: 'monitor', confirmation: choose['confirmation'] as String);
    await until(() => rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final got = rx.named(ownerDecisionRecorded);
    expect(got, hasLength(1));
    final record = outbox.read('${rx.data(got.single)['event_id']}')!;
    final delivery = (record['deliveries'] as Map).values.single as Map;
    expect(delivery['state'], 'delivered');
    expect(delivery['attempts'], greaterThan(1));
    // Monitor status: committed and accepted by the webhook; receipt never claimed.
    final summary = te.summaries('demo').firstWhere((s) => s['event_id'] == rx.data(got.single)['event_id']);
    final stages = summary['stages'] as Map;
    expect(stages['committed'], isTrue);
    expect(stages['webhook_accepted'], 1);
    expect(stages['chatgpt_receipt'], 'not_observable');
    expect(stages['message_displayed_or_pushed'], 'unknown');
  });

  test('existing subscribers are untouched; a subscription that did not ask for the new types never receives them; a later subscription gets no earlier transition', () async {
    // A second principal subscribes only to the original types.
    await subs.subscribe('principal-2', {
      'name': executionCompleted,
      'arguments': {'project_id': 'demo'},
      'delivery': {'mode': 'webhook', 'url': 'https://receiver.example.com/cb/legacy', 'secret': _secret},
      'cursor': null,
    });
    final e = await completeRun();
    final id = await raiseDecision(e);
    final offered = center.get('demo', id)!;
    final choose = (offered['actions'] as List).cast<Map>().firstWhere((a) => a['option'] == 'defer');
    center.submit('demo', id, outcome: 'choose', option: 'defer', expectedVersion: offered['version'] as String, userRequest: 'Confirmed: defer.', caller: const {'channel': 'monitor', 'authenticated': true, 'access': 'local'}, source: 'monitor', confirmation: choose['confirmation'] as String);
    await until(() => rx.named(ownerDecisionRecorded).isNotEmpty);
    await settle();
    final legacySub = McpEventSubscriptions.subscriptionId('principal-2', 'https://receiver.example.com/cb/legacy', executionCompleted, {'project_id': 'demo'});
    expect(rx.named(ownerDecisionRecorded).where((x) => x['_sub'] == legacySub), isEmpty);
    expect(rx.named(workStarted).where((x) => x['_sub'] == legacySub), isEmpty);
    // The original subscription set still holds every original name.
    final names = {for (final s in subs.all()) s['name']};
    expect(names, containsAll(['execution.completed', 'owner.decision_required', 'work.blocked', 'work.failed', 'automation.stopped', 'work.ended']));
    // A later subscription to the new type does not receive the earlier event.
    final count = rx.named(ownerDecisionRecorded).length;
    await subscribe('principal-3', ownerDecisionRecorded, 'https://receiver.example.com/cb/late');
    await settle();
    expect(rx.named(ownerDecisionRecorded).length, count);
  });
}
