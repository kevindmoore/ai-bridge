import 'dart:convert';
import 'dart:io';

import '../review/owner_decisions.dart';
import '../errors.dart';
import 'decision_aftermath.dart';
import 'monitor_state.dart';
import 'monitor_view_cache.dart';
import 'monitor_owner_actions.dart';

const _maxBody = 16 * 1024;

/// `/monitor/api/approvals/…`: the Owner Approval Center.
///
/// - `GET approvals`: every decision, grouped (Needs My Decision,
///   Resolved / History).
/// - `GET approvals/<project>/<decision>`: one decision in full.
/// - `POST approvals/<project>/<decision>`: the owner's action. It needs the
///   custom header `X-Bridge-Monitor-Action: decision` (never sent by a
///   cross-site form, and its preflight is never granted), the version the
///   decision was shown at, and the exact confirmation text the owner
///   confirmed. The identity is the one the routes established (this Mac's
///   user, or a relay session signed in with the owner passphrase), never
///   anything in the body.
class MonitorApprovals {
  MonitorApprovals(this.service, {required this.ownerActions});

  /// Shared views per state revision (set by the Monitor API); null builds on
  /// every read.
  ViewCache? views;

  final MonitorOwnerActions ownerActions;

  final MonitorService service;

  /// Where the work stands after [d] was decided, or null when [d] is still
  /// open or belongs to an older execution (its history is not the project's
  /// present state). Recomputed per read from the shared continuation
  /// assessment; nothing is stored.
  Map<String, Object?>? _aftermath(
    Map d, [
    Map<String, Map<String, Object?>>? assessed,
  ]) {
    final reconciler = service.reconciler;
    final project = '${d['project']}';
    if (reconciler == null || d['open'] == true) return null;
    final a = (assessed ?? {})[project] ??= reconciler.assess(project);
    if (a['predecessor'] != d['execution_id']) return null;
    return decisionAftermath(a, decision: d);
  }

  Map<String, Object?> _decisionAccess(
    Map d, {
    required bool remote,
    required bool owner,
    Map<String, Map<String, Object?>>? assessed,
  }) => {
    ...Map<String, Object?>.from(d),
    'after': ?_aftermath(d, assessed),
    'actions': [
      for (final a in (d['actions'] as List? ?? const []).cast<Map>())
        {
          ...a,
          'available':
              owner &&
              !(remote &&
                  service.approvals!.authorizationsLocalOnly &&
                  d['category'] == 'protected_operation' &&
                  a['outcome'] == 'approve'),
          if (remote &&
              service.approvals!.authorizationsLocalOnly &&
              d['category'] == 'protected_operation' &&
              a['outcome'] == 'approve')
            'unavailable_reason':
                'This deployment explicitly restricts protected-operation authorization to the Mac. Other supported owner decisions remain available remotely.',
        },
    ],
  };

  Future<void> handle(
    HttpRequest req,
    List<String> parts, {
    required bool remote,
    bool owner = false,
  }) async {
    if (req.method != 'GET' && !owner) {
      return _json(req, 403, {'error': 'owner_authentication_required'});
    }
    final c = service.approvals;
    if (c == null) {
      return _json(req, 404, {'error': 'Owner decisions are not tracked.'});
    }
    if (parts.length == 1 && req.method == 'GET') {
      Map<String, Object?> build() {
        final data = c.overview();
        final assessed = <String, Map<String, Object?>>{};
        return {
          ...data,
          for (final key in ['needs_decision', 'history'])
            key: [
              for (final d in (data[key] as List? ?? const []).cast<Map>())
                _decisionAccess(
                  d,
                  remote: remote,
                  owner: owner,
                  assessed: assessed,
                ),
            ],
          'remote': remote,
          'allow_launch':
              !remote &&
              ownerActions.allowLaunch &&
              ownerActions.launch != null,
          'owner_controls': ownerActions.overview(),
        };
      }

      return _json(
        req,
        200,
        views?.sync('approvals|$remote|$owner', build) ?? build(),
      );
    }
    if (parts.length != 3) return _json(req, 404, {'error': 'not_found'});
    final project = service.manager.config.activeProject(parts[1]);
    if (project == null) return _json(req, 404, {'error': 'Unknown project.'});
    if (parts[2] == 'close-all' && req.method == 'GET') {
      // What closing every open decision of the project would close, and the
      // exact confirmation text listing them.
      return _json(req, 200, {
        ...c.closeAllPreview(project.id),
        'available': owner,
      });
    }
    if (req.method == 'GET') {
      final d = c.get(project.id, parts[2]);
      return d == null
          ? _json(req, 404, {'error': 'Unknown decision.'})
          : _json(req, 200, _decisionAccess(d, remote: remote, owner: owner));
    }
    if (req.method != 'POST') return _json(req, 405, {'error': 'GET or POST.'});
    final received = DateTime.now().toUtc();
    final clock = Stopwatch()..start();
    final Object? j;
    try {
      final bytes = <int>[];
      await for (final chunk in req) {
        bytes.addAll(chunk);
        if (bytes.length > _maxBody) {
          return await _json(req, 413, {'error': 'Request too large.'});
        }
      }
      j = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      return _json(req, 400, {'error': 'Invalid JSON.'});
    }
    if (req.headers.value('x-bridge-monitor-action') != 'decision' ||
        j is! Map ||
        j['confirmation'] is! String ||
        (parts[2] != 'controls' &&
            (j['expected_version'] is! String ||
                (parts[2] != 'close-all' && j['outcome'] is! String)))) {
      return _json(req, 400, {
        'error':
            'An owner action needs its explicit confirmation, the decision '
            'version and the outcome. Nothing was recorded.',
      });
    }
    if (remote &&
        parts[2] == 'controls' &&
        !MonitorOwnerActions.remoteApprovalActions.contains(j['action'])) {
      return _json(req, 403, {
        'error': 'operation_unavailable_remotely',
        'reason':
            'Only exact assignment and owner-decision approvals are supported remotely; automation and scope controls remain local.',
      });
    }
    if (parts[2] == 'controls') {
      try {
        return await _json(
          req,
          200,
          await ownerActions.submit(
            project.id,
            j,
            remote: remote,
            owner: owner,
          ),
        );
      } on StateError catch (e) {
        return _json(req, 409, {'error': e.message});
      } on ArgumentError catch (e) {
        return _json(req, 400, {'error': '${e.message}'});
      } on ToolError catch (e) {
        return _json(req, 409, {'error': e.message});
      } on FormatException catch (e) {
        return _json(req, 409, {
          'error': 'Invalid request: ${e.message}',
        });
      } on FileSystemException catch (e) {
        return _json(req, 409, {
          'error': 'The approval could not be recorded: ${e.message}',
        });
      }
    }
    final comment = j['comment'] is String ? j['comment'] as String : null;
    if (parts[2] == 'close-all') {
      try {
        final r = c.closeAll(
          project.id,
          expectedVersion: j['expected_version'] as String,
          confirmation: j['confirmation'] as String,
          requestId: j['request_id'] is String
              ? j['request_id'] as String
              : null,
          reason: comment,
          caller: {
            'channel': 'monitor',
            'authenticated': true,
            'access': remote ? 'remote' : 'local',
          },
          source: 'monitor',
        );
        return await _json(req, 200, {...r, 'durable': true});
      } on DecisionConflict catch (e) {
        return _json(req, 409, {'error': e.message, 'current': e.current});
      } on StateError catch (e) {
        return _json(req, 403, {'error': e.message});
      } on ArgumentError catch (e) {
        return _json(req, 400, {'error': '${e.message}'});
      }
    }
    final bodyMs = clock.elapsedMilliseconds;
    try {
      final r = c.submit(
        project.id,
        parts[2],
        outcome: j['outcome'] as String,
        option: j['option'] is String ? j['option'] as String : null,
        expectedVersion: j['expected_version'] as String,
        confirmation: j['confirmation'] as String,
        requestId: j['request_id'] is String ? j['request_id'] as String : null,
        comment: comment,
        userRequest:
            'Confirmed in the Bridge Monitor: ${j['confirmation']}'
            '${comment == null || comment.trim().isEmpty ? '' : ' Owner comment: ${comment.trim()}'}',
        caller: {
          'channel': 'monitor',
          'authenticated': true,
          'access': remote ? 'remote' : 'local',
        },
        source: 'monitor',
      );
      // The commit above is durable before anything below runs. The
      // continuation reconciliation and any launch are separate, later
      // steps: the assessment is only a read of where they stand.
      final committed = DateTime.now().toUtc();
      final commitMs = clock.elapsedMilliseconds - bodyMs;
      final decision = Map<String, Object?>.from(r['decision'] as Map);
      final access = _decisionAccess(
        decision,
        remote: remote,
        owner: owner,
      );
      final assessMs = clock.elapsedMilliseconds - bodyMs - commitMs;
      return await _json(req, 200, {
        ...r,
        'decision': access,
        'durable': true,
        'after': ?access['after'],
        'timings': {
          'request_received_at': received.toIso8601String(),
          'durable_commit_at': committed.toIso8601String(),
          'response_sent_at': DateTime.now().toUtc().toIso8601String(),
          'read_body_ms': bodyMs,
          'durable_commit_ms': commitMs,
          'status_assessment_ms': assessMs,
          'server_total_ms': clock.elapsedMilliseconds,
        },
      });
    } on DecisionConflict catch (e) {
      return _json(req, 409, {'error': e.message, 'current': e.current});
    } on StateError catch (e) {
      return _json(req, 403, {'error': e.message});
    } on ArgumentError catch (e) {
      return _json(req, 400, {'error': '${e.message}'});
    }
  }

  static Future<void> _json(HttpRequest req, int status, Object body) async {
    req.response
      ..statusCode = status
      ..headers.set('Content-Type', 'application/json; charset=utf-8')
      ..add(utf8.encode(jsonEncode(body)));
    await req.response.close();
  }

  /// Whether [path] is an owner action the remote (relay) view may post:
  /// only approval-center paths. `controls` additionally checks the exact
  /// approval-action allowlist and the route's verified owner identity.
  static bool isRemoteAction(String method, String path) {
    if (method != 'POST') return false;
    final parts = Uri.parse(path).pathSegments;
    return parts.length == 5 &&
        parts[0] == 'monitor' &&
        parts[1] == 'api' &&
        parts[2] == 'approvals';
  }
}
