import 'dart:convert';

import 'package:test/test.dart';

import 'support_review.dart';

/// The tool list ChatGPT fetches (tools/list) carries what the cloud
/// fallback needs.
void main() {
  late Harness h;
  setUp(() async => h = await Harness.create());
  tearDown(() async {
    await h.shutdown();
    h.dispose();
  });

  Map<String, Object?> props(String tool) {
    final d = h.tools.definitions().firstWhere((t) => t['name'] == tool);
    return ((d['inputSchema'] as Map)['properties'] as Map)
        .cast<String, Object?>();
  }

  test('set_review_status exposes review_token; get_pending_handoff accepts '
      'source scheduled_task; get_automation_status is read-only', () {
    expect(
      (props('set_review_status')['review_token'] as Map)['type'],
      'integer',
    );
    expect(
      (props('get_pending_handoff')['source'] as Map)['enum'],
      contains('scheduled_task'),
    );
    final auto = h.tools.definitions().firstWhere(
      (t) => t['name'] == 'get_automation_status',
    );
    expect((auto['annotations'] as Map?)?['readOnlyHint'], isTrue);
  });
  test(
    'owner summary contract separates evidence sentences and option labels from action scope',
    () {
      final summary = props('set_review_status')['decision_summary'] as Map;
      final fields = summary['properties'] as Map;
      expect(
        fields.keys,
        containsAll(['title', 'explanation', 'evidence', 'options']),
      );
      expect((fields['evidence'] as Map)['items'], {'type': 'string'});
      final option =
          ((fields['options'] as Map)['items'] as Map)['properties'] as Map;
      expect(
        option.keys,
        containsAll([
          'id',
          'title',
          'description',
          'button_label',
          'consequence',
          'authorizes',
        ]),
      );
      expect(
        fields.keys,
        containsAll([
          'recommendation',
          'blocked',
          'may_continue',
          'references',
          'separate_issues',
        ]),
      );
    },
  );

  test('all tool definitions are valid JSON encodable schemas, including agent tools', () {
    final defs = h.tools.definitions();
    final encoded = jsonEncode(defs);
    expect(encoded, isNotEmpty);

    final names = defs.map((d) => d['name'] as String).toList();
    expect(names, containsAll(['get_agent_capabilities', 'run_agent_task', 'run_claude_task']));

    final caps = defs.firstWhere((d) => d['name'] == 'get_agent_capabilities');
    expect((caps['annotations'] as Map?)?['readOnlyHint'], isTrue);

    final agentTask = defs.firstWhere((d) => d['name'] == 'run_agent_task');
    final agentProps = (agentTask['inputSchema'] as Map)['properties'] as Map;
    expect(agentProps['agent'], isNotNull);
    expect((agentProps['agent'] as Map)['enum'], isA<List>());
    expect((agentProps['agent'] as Map)['enum'], contains('agy'));
    expect((agentProps['agent'] as Map)['enum'], contains('claude'));

    final claudeTask = defs.firstWhere((d) => d['name'] == 'run_claude_task');
    expect(claudeTask['description'], contains('Claude-only'));
  });
}
