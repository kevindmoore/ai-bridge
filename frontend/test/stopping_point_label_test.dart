import 'package:bridge_monitor/data/models.dart';
import 'package:bridge_monitor/state/presentation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support.dart' as fixture;

Project withPoints(List<Map<String, dynamic>> points, {String state = 'enabled'}) {
  final raw = Map<String, dynamic>.from((fixture.overview()['projects'] as List).first as Map);
  raw['automation'] = {...(raw['automation'] as Map? ?? {}), 'state': state, 'stopping_points': points};
  return Project(raw);
}

void main() {
  test('the Monitor shows the Bridge\'s own label for the most urgent stopping point, the one its event carries', () {
    final label = 'Blocked: original source material required';
    final p = withPoints([
      {'name': 'automation.stopped', 'label': 'Automation paused'},
      {'name': 'work.blocked', 'label': label, 'event_id': 'evt-sp-blocked_material-0123456789ab-o1'},
      {'name': 'owner.decision_required', 'label': 'Waiting for your decision'},
    ], state: 'paused');
    expect(stoppingPointLabel(p), label);
    expect(projectStatus(p, null, null, true), label);
  });

  test('without stopping points, or from an older Bridge, the existing status wording is unchanged', () {
    expect(stoppingPointLabel(withPoints(const [])), isNull);
    expect(projectStatus(withPoints(const [], state: 'paused'), null, null, true), 'Paused');
    final raw = Map<String, dynamic>.from((fixture.overview()['projects'] as List).first as Map)..['automation'] = {'state': 'stopped'};
    expect(projectStatus(Project(raw), null, null, true), 'Stopped');
  });

  test('a running execution is shown as running even while a stopping point is listed (nothing claims it is stopped)', () {
    final p = Project({...Map<String, dynamic>.from((fixture.overview(active: true)['projects'] as List).first as Map)});
    final raw = Map<String, dynamic>.from(p.raw)..['automation'] = {'state': 'paused', 'stopping_points': [{'name': 'automation.stopped', 'label': 'Automation paused'}]};
    expect(projectStatus(Project(raw), null, null, true), 'Execution running');
  });
}
