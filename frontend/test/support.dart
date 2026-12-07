import 'dart:async';

import 'package:dio/dio.dart';
import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/data/events.dart';
import 'package:bridge_monitor/data/models.dart';

Json overview({
  String latest = 'e1',
  String review = 'reviewed',
  bool remote = false,
  bool active = false,
}) => {
  'read_only': remote,
  'allow_launch': true,
  'allow_stop': true,
  'projects': [
    for (final id in ['demo', 'other'])
      {
        'id': id,
        'name': id == 'demo' ? 'Demo project' : 'Other project',
        'automation': {'state': 'enabled'},
        'autonomy': {'enabled': false},
        'executions': [
          if (active && id == 'demo')
            {
              'id': 'running',
              'objective': 'Current focused engineering',
              'lifecycle': 'running',
              'started_at': '2026-10-31T20:00:00Z',
            },
          {
            'id': id == 'demo' ? latest : 'other-e',
            'objective': 'Verified engineering milestone',
            'lifecycle': 'completed',
            'finished_at': '2026-10-31T19:00:00Z',
            'review_status': review,
            'acceptance_met': review == 'reviewed',
          },
        ],
      },
  ],
};
Json automation(String project) => {
  'project': project,
  'state': 'enabled',
  'continuation': {
    'predecessor': project == 'demo' ? 'e1' : 'other-e',
    'state': 'not_proposed',
    'blocked_because': 'No next assignment was published.',
  },
  'task_types': {
    'suggested': '',
    'target': {
      'project': project,
      'workspace': '/fixture/$project',
      'branch': 'main',
    },
    'options': [
      {
        'value': '',
        'label': 'Start new task',
        'allowed': true,
        'explanation': 'Start unrelated work.',
      },
    ],
  },
};
Json owner() => {
  'needs_decision': [],
  'owner_controls': [
    for (final project in ['demo', 'other'])
      {
        'project': project,
        'workspace': '/fixture/$project',
        'autonomy_version': 'version-one',
        'autonomy': {'enabled': false},
        'roots': [
          {
            'id': project == 'demo' ? 'e1' : 'other-e',
            'objective': 'A coherent development objective',
            'review': 'reviewed',
          },
        ],
        'protected_exclusions': [
          'Production deployment',
          'Protected source data',
        ],
        'authorizations': [],
      },
  ],
};
Json review(String id) => {
  'project': id == 'other-e' ? 'other' : 'demo',
  'execution_id': id,
  'status': 'reviewed',
  'decision': {
    'status': 'reviewed',
    'acceptance_met': true,
    'at': '2026-10-31T19:01:00Z',
    'note': 'Focused regression checks passed; application improvement was not assessed.',
  },
};

class FakeApi extends BridgeApi {
  FakeApi() : super(Dio());
  Json current = overview();
  final posted = <({String path, Json body, String action})>[];
  final handlers = <String, Future<Json> Function()>{};
  Future<Json> Function(String, Json, String)? onPost;
  Future<void> Function()? onLogout;
  @override
  Future<void> logout() async {
    if (onLogout != null) await onLogout!();
  }

  /// Stamps a fake response carries (a test sets this to model server revisions).
  Stamp? Function(String path)? stampFor;

  /// Every path read, in order (with any query string).
  final gets = <String>[];

  @override
  Future<Json> get(String path, {void Function(Stamp)? onStamp}) async {
    gets.add(path);
    final body = await _get(handlers.containsKey(path) ? path : path.split('?').first);
    final stamp = stampFor?.call(path);
    if (stamp != null) onStamp?.call(stamp);
    return body;
  }

  Future<Json> _get(String path) async {
    if (handlers[path] != null) return handlers[path]!();
    if (path == 'overview') return current;
    if (path == 'approvals') return owner();
    final parts = path.split('/');
    if (parts.length == 3 &&
        parts.first == 'projects' &&
        parts.last == 'automation') {
      return automation(parts[1]);
    }
    if (parts.first == 'executions') {
      if (parts.last == 'review') return review(parts[1]);
      if (parts.last == 'prompt') {
        return {
          'execution_id': parts[1],
          'project': 'demo',
          'prompt': 'Exact persisted instructions.',
          'objective': 'A coherent objective',
        };
      }
      if (parts.last == 'events') return {'events': [], 'complete': true};
      return {
        'execution': {'id': parts[1]},
        'checks': [],
        'files': [],
      };
    }
    return {};
  }

  @override
  Future<Json> post(String path, Json body, String action) async {
    posted.add((path: path, body: body, action: action));
    if (onPost != null) return onPost!(path, body, action);
    return {'launch_state': 'Recorded exact owner action.'};
  }
}

class FakeConnection implements EventConnection {
  final controller = StreamController<BridgeEvent>.broadcast(sync: true);
  bool closed = false;
  @override
  Stream<BridgeEvent> get events => controller.stream;
  @override
  void close() {
    if (!closed) {
      closed = true;
      // May be called from inside an event handler of this very connection.
      scheduleMicrotask(() => unawaited(controller.close()));
    }
  }
}

class FakeEvents implements BridgeEvents {
  final connections = <String, List<FakeConnection>>{};
  final networkBackController = StreamController<void>.broadcast();
  @override
  Stream<void> get networkBack => networkBackController.stream;
  @override
  EventConnection open(String path) {
    final c = FakeConnection();
    connections.putIfAbsent(path, () => []).add(c);
    return c;
  }

  void send(String path, String type, Json data) =>
      connections[path]!.last.controller.add(BridgeEvent(type, data));
}

Future<void> flush() async {
  await Future<void>.delayed(Duration.zero);
}
