import 'dart:convert';
import 'dart:io';

/// Finished executions of [project] whose review is still `not_reviewed`,
/// read-only from the Bridge state under [stateDir]/executions. Oldest first.
List<Map<String, Object?>> unreviewedExecutions(
  String stateDir,
  String project,
) {
  final root = Directory('$stateDir/executions');
  if (!root.existsSync()) return [];
  final found = <Map<String, Object?>>[];
  for (final d in root.listSync().whereType<Directory>()) {
    try {
      final meta =
          jsonDecode(File('${d.path}/meta.json').readAsStringSync()) as Map;
      if (meta['project_id'] != project) continue;
      final state = '${meta['state']}';
      if (state == 'queued' || state == 'running' || state == 'finalizing') {
        continue;
      }
      final completion = File('${d.path}/completion.json');
      if (!completion.existsSync()) continue;
      final rec = jsonDecode(completion.readAsStringSync()) as Map;
      if ((rec['review'] as Map?)?['status'] != 'not_reviewed') continue;
      found.add({
        'execution_id': '${meta['id']}',
        'state': state,
        'finished_at': meta['finished_at'],
      });
    } catch (_) {
      // An unreadable record is skipped here; the supervisor sees it through
      // the Bridge tools.
    }
  }
  found.sort(
    (a, b) => '${a['finished_at']}'.compareTo('${b['finished_at']}'),
  );
  return found;
}

/// The start-up catch-up event, or null when nothing is waiting.
Map<String, Object?>? catchUpEvent(
  String stateDir,
  String project, {
  DateTime? now,
}) {
  final pending = unreviewedExecutions(stateDir, project);
  if (pending.isEmpty) return null;
  final stamp = (now ?? DateTime.now().toUtc()).millisecondsSinceEpoch;
  final list = pending
      .map((e) => '${e['execution_id']} (${e['state']})')
      .join(', ');
  return {
    'event_id': 'evt-catchup-$stamp',
    'execution_id': pending.last['execution_id'],
    'project': project,
    'state': 'catch_up',
    'finished_at': pending.last['finished_at'],
    'review_status': 'not_reviewed',
    'catch_up': true,
    'summary_line':
        'Catch-up: ${pending.length} finished execution(s) of $project await your review: $list. Review each with get_execution_summary.',
  };
}
