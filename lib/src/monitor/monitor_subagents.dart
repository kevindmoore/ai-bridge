import 'monitor_event_model.dart';

/// Subagents started by Claude Code, keyed by the Agent tool call id.
///
/// A subagent is running from its `task_started` (or Agent tool call) until
/// its `task_notification`. For a synchronous subagent with no
/// notification, the Agent tool result ends it. Background subagents return
/// an Agent tool result immediately, so that result alone does not end them.
class SubagentTracker {
  final Map<String, Map<String, Object?>> _byId = {};

  void apply(MonitorEvent e) {
    if (e.kind == 'tool' && (e.tool == 'Agent' || e.tool == 'Task')) {
      _entry(e.id)?.addAll({
        'description': e.target,
        'started_at': e.ts,
        'status': 'running',
      });
    } else if (e.kind == 'subagent' && e.status == 'running') {
      final s = _entry(e.ref);
      s?.addAll({'type': e.agent, 'background': true});
      s?.putIfAbsent('description', () => e.target);
      s?['status'] = 'running';
    } else if (e.kind == 'subagent') {
      _entry(e.ref)?.addAll({
        'status': e.status == 'ok' ? 'completed' : 'failed',
        'finished_seq': e.seq,
        'summary': e.target,
      });
    } else if (e.kind == 'progress') {
      _entry(e.ref)?.addAll({'last_activity': e.title, 'last_seq': e.seq});
    } else if (e.parent != null && (e.kind == 'tool' || e.kind == 'result')) {
      final s = _entry(e.parent);
      s?.putIfAbsent('type', () => e.agent);
      if (e.kind == 'tool') {
        s?['last_activity'] =
            '${e.title}${e.target != null ? ': ${e.target}' : ''}';
        s?['last_at'] = e.ts;
        s?['tool_calls'] = ((s['tool_calls'] as int?) ?? 0) + 1;
      }
    } else if (e.kind == 'result' && _byId.containsKey(e.ref)) {
      final s = _byId[e.ref]!;
      if (s['background'] != true && s['status'] == 'running') {
        s['status'] = e.status == 'ok' ? 'completed' : 'failed';
        s['finished_at'] = e.ts;
      }
    }
  }

  Map<String, Object?>? _entry(String? id) =>
      id == null ? null : _byId.putIfAbsent(id, () => {'id': id});

  int get running => _byId.values.where((s) => s['status'] == 'running').length;
  int get started => _byId.length;

  Map<String, Object?>? latestRunning() =>
      _byId.values.where((s) => s['status'] == 'running').lastOrNull;

  /// [ended]: the execution is over, so still-"running" ones are unknown.
  List<Map<String, Object?>> list({required bool ended}) => [
    for (final s in _byId.values)
      {
        ...s,
        if (ended && s['status'] == 'running') 'status': 'unknown',
        if (ended && s['status'] == 'running')
          'note': 'No completion event before the execution ended.',
      },
  ];
}
