import '../diagnostics.dart';
import '../http/mcp_activity.dart' show toolListSignature;
import '../errors.dart';
import '../log.dart';
import 'mcp_events.dart';
import 'tools.dart';

const serverName = 'ai-bridge';

/// Bumped when the tool list changes, so clients that cache it by server
/// version know to fetch it again.
const serverVersion = '0.5.0';

/// Legacy (initialize-based) protocol revisions this server speaks, newest
/// first.
const supportedProtocolVersions = ['2025-11-25', '2025-06-18', '2025-03-26'];

/// Modern (stateless, per-request `_meta`) revisions: MCP 2.0.
const modernProtocolVersions = ['2026-07-28'];
const metaProtocolVersion = 'io.modelcontextprotocol/protocolVersion';

/// `UnsupportedProtocolVersionError` and `HeaderMismatchError` (2026-07-28).
const unsupportedProtocolVersion = -32022;
const headerMismatch = -32020;

const serverInstructions = '''
Bridge to Claude Code on the user's Mac for approved projects. Workflow: read get_project_status (STATUS.md) and, when needed, get_project_context; send one substantial, coherent engineering assignment with run_claude_task; it returns an execution_id at once and runs for minutes to hours; check it with get_task_result (wait_seconds up to 100). Evaluate the bridge-verified evidence (diff, tests, STATUS.md) separately from Claude Code's own claims. One task per project at a time; stop_claude_task cancels. For an independent review of finished work use get_execution_summary, get_review_evidence, get_error_report, get_test_evidence, get_code_changes, get_execution_events and get_project_file (all read-only), then record your decision with set_review_status. To be told when a task finishes, subscribe to the MCP event execution.completed for the project; when it arrives, call get_pending_handoff with that project and source "mcp_event" and follow its action (review only with the review_token it returns; wait means another path is reviewing). Without a subscription, the user returns to the conversation (or a scheduled task calls get_pending_handoff). Visibility rule: before every run_claude_task, show the user in your reply the complete, untruncated assignment, its objective, acceptance criteria, batch cycle, and whether it starts automatically; never launch work the user cannot read. The user controls automation: pause_automation, stop_automation and resume_automation (resume only when the user asks in their own words); when get_pending_handoff says paused or stopped, start nothing. With persistent autonomous development, record correctable engineering failures as needs_correction (with open_issues) and, when get_pending_handoff says start_correction_cycle, launch one corrective successor with continuation_kind="correction"; never turn a failed review into an accepted one.

If get_automation_status shows request_queue.next_for_reviewer with eligible true, the owner has a waiting request: after the independent review, propose exactly that request with propose_next_assignment and its queue_id (its saved text is used as written; never ask the owner to retype it). It follows every normal review, approval and authorization rule; a needed correction goes first, and requests are taken in order.

After independent review, persist a complete proposal with propose_next_assignment, naming the exact project, follows_execution_id, continuation_kind, objective, full assignment, acceptance_criteria, milestone and correction findings/tests. starts_automatically true durably schedules it only under existing explicit project autonomy/batch authority; false requires exact owner approval even when autonomy is enabled. Automation Enabled is not autonomous permission. Launch a stored proposal with run_claude_task(project, proposal_id), without copying or overriding fields. In owner-approved mode, show the full proposal and use submit_assignment_decision only after the owner explicitly approves or rejects its exact proposal_id in a direct conversation, quoting user_request; never from an event-triggered or scheduled run. The Monitor can approve/reject it without prompt re-entry. Protected operations and cancelled-execution recovery always retain their separate gates. If this client lacks the refreshed tool, ask for plugin rescan or the Monitor proposal action; never invent an API. No proposal means explicit idle, not invented work. Record the posted owner report with record_owner_report, including the actual successor ID if one exists; an event receipt is never an independent review.''';

/// Stateless JSON-RPC dispatcher for MCP requests.
class McpProtocol {
  McpProtocol(this.tools, {this.events});

  final BridgeTools tools;

  /// MCP Events subscriptions (modern requests only); null: no events.
  McpEventSubscriptions? events;

  /// Sanitized activity callback: kind plus tool name, outcome, timing,
  /// execution id and the route identifiers of [_routeArgs]. Never prompts,
  /// notes or other arguments and results.
  void Function(String kind, Map<String, Object?> data)? observer;

  /// Returns the response for [message], or null for notifications.
  /// [caller] is who sent it, as the HTTP layer verified and observed it
  /// (OAuth client, user agent, route); recorded with the activity.
  Future<Map<String, Object?>?> handle(
    Object? message, {
    Map<String, Object?> caller = const {},
  }) async {
    if (message is! Map<String, Object?>) {
      return _error(null, -32600, 'Invalid Request');
    }
    final id = message['id'];
    final method = message['method'];
    final isNotification = !message.containsKey('id');
    if (message['jsonrpc'] != '2.0' || method is! String) {
      // Responses from the client (e.g. to server requests) are ignored.
      if (message.containsKey('result') || message.containsKey('error')) {
        return null;
      }
      return _error(id, -32600, 'Invalid Request');
    }
    if (isNotification) return null;
    final params = (message['params'] as Map<String, Object?>?) ?? const {};
    // Modern (2026-07-28) requests carry their version in _meta: served
    // statelessly, no initialize. Everything else is the legacy era.
    final meta = params['_meta'];
    final version = meta is Map ? meta[metaProtocolVersion] : null;
    if (version != null) {
      if (!modernProtocolVersions.contains(version)) {
        return _error(
          id,
          unsupportedProtocolVersion,
          'Unsupported protocol version',
          {
            'supported': [
              ...modernProtocolVersions,
              ...supportedProtocolVersions,
            ],
            'requested': version,
          },
        );
      }
      return _modern(id, method, params, caller);
    }
    try {
      switch (method) {
        case 'initialize':
          return _result(id, _initialize(params, caller));
        case 'ping':
          return _result(id, {});
        case 'tools/list':
          final defs = tools.definitions();
          // Method and count only (never arguments): shows whether a
          // client actually fetched the current tool list.
          log('MCP tools/list → ${defs.length} tools.');
          observer?.call('tools_list', {
            'count': defs.length,
            'names': [for (final d in defs) d['name']],
            'signature': toolListSignature(defs),
            ..._who(caller),
          });
          return _result(id, {'tools': defs});
        case 'tools/call':
          return _result(id, await _call(params, caller));
        case 'resources/list':
          return _result(id, {'resources': []});
        case 'resources/templates/list':
          return _result(id, {'resourceTemplates': []});
        case 'prompts/list':
          return _result(id, {'prompts': []});
        default:
          return _error(id, -32601, 'Method not found: $method');
      }
    } on FormatException catch (e) {
      return _error(id, -32602, 'Invalid params: ${e.message}');
    } catch (e, st) {
      return _internal(id, method, e, st);
    }
  }

  /// A JSON-RPC internal error that names its reference, so "Internal error" is never all a caller learns. The full
  /// exception and stack trace stay in the server log under the same reference.
  Map<String, Object?> _internal(
    Object? id,
    String method,
    Object e,
    StackTrace st,
  ) {
    final reference = logInternalFailure('MCP $method', e, st);
    return _error(
      id,
      -32603,
      'Internal error (reference $reference): ${sanitizeError(e)}',
      {'reference': reference, 'type': '${e.runtimeType}'},
    );
  }

  /// MCP 2.0 (2026-07-28): `server/discover`, tools and MCP Events. Every
  /// result carries `resultType` and the server's identity in `_meta`.
  Future<Map<String, Object?>> _modern(
    Object? id,
    String method,
    Map<String, Object?> params,
    Map<String, Object?> caller,
  ) async {
    Map<String, Object?> done(Map<String, Object?> r) => _result(id, {
      ...r,
      'resultType': 'complete',
      '_meta': {
        'io.modelcontextprotocol/serverInfo': {
          'name': serverName,
          'version': serverVersion,
        },
      },
    });
    final principal = '${caller['principal'] ?? 'owner'}';
    final ev = events;
    try {
      switch (method) {
        case 'server/discover':
          observer?.call('discover', _who(caller));
          return done({
            'supportedVersions': modernProtocolVersions,
            'capabilities': {'tools': {}, 'events': ?(ev == null ? null : {})},
            'instructions': serverInstructions,
            'ttlMs': 3600000,
            'cacheScope': 'private',
          });
        case 'tools/list':
          final defs = tools.definitions();
          observer?.call('tools_list', {
            'count': defs.length,
            'names': [for (final d in defs) d['name']],
            'signature': toolListSignature(defs),
            ..._who(caller),
          });
          return done({
            'tools': defs,
            'ttlMs': 300000,
            'cacheScope': 'private',
          });
        case 'tools/call':
          return done(await _call(params, caller));
        case 'events/list' when ev != null:
          final defs = eventDefinitions([
            for (final p in tools.config.activeProjects) p.id,
          ]);
          observer?.call('events_list', {
            'count': defs.length,
            ..._who(caller),
          });
          return done({'events': defs});
        case 'events/subscribe' when ev != null:
          final r = await ev.subscribe(principal, params);
          observer?.call('events_subscribe', {
            'subscription': r['id'],
            ..._who(caller),
          });
          return done(r);
        case 'events/unsubscribe' when ev != null:
          final r = ev.unsubscribe(principal, params);
          observer?.call('events_unsubscribe', _who(caller));
          return done(r);
        default:
          return _error(id, -32601, 'Method not found: $method');
      }
    } on McpProtocolError catch (e) {
      // Code and reason only: never the callback URL or the secret.
      observer?.call('events_error', {
        'method': _clip(method, 40),
        'code': e.code,
        if (e.data?['reason'] is String) 'reason': e.data!['reason'],
        ..._who(caller),
      });
      return _error(id, e.code, e.message, e.data);
    } on FormatException catch (e) {
      return _error(id, -32602, 'Invalid params: ${e.message}');
    } catch (e, st) {
      return _internal(id, method, e, st);
    }
  }

  /// The caller as the HTTP layer verified and observed it. Requests are
  /// stateless (no MCP session), so a tool call is attributed by its own
  /// headers (user agent), never by an earlier `initialize`: one OAuth
  /// client is shared by ChatGPT, Work and Codex.
  Map<String, Object?> _who(Map<String, Object?> caller) =>
      caller.isEmpty ? const {} : {'caller': caller};

  Map<String, Object?> _initialize(
    Map<String, Object?> params,
    Map<String, Object?> caller,
  ) {
    final requested = params['protocolVersion'];
    final version = supportedProtocolVersions.contains(requested)
        ? requested as String
        : supportedProtocolVersions.first;
    final client = params['clientInfo'];
    final name = _clip('${client is Map ? client['name'] : 'unknown'}', 60);
    observer?.call('initialize', {
      'client': name,
      'protocol': version,
      ..._who(caller),
    });
    log(
      'MCP initialize from ${client is Map ? client['name'] : 'unknown'} '
      '(protocol $requested → $version).',
    );
    return {
      'protocolVersion': version,
      'capabilities': {
        'tools': {'listChanged': false},
      },
      'serverInfo': {
        'name': serverName,
        'title': 'ChatGPT ↔ AI Bridge',
        'version': serverVersion,
      },
      'instructions': serverInstructions,
    };
  }

  Future<Map<String, Object?>> _call(
    Map<String, Object?> params,
    Map<String, Object?> caller,
  ) async {
    final name = params['name'];
    if (name is! String) throw const FormatException('missing tool name');
    final args = params['arguments'] ?? const <String, Object?>{};
    if (args is! Map<String, Object?>) {
      throw const FormatException('arguments must be an object');
    }
    final sw = Stopwatch()..start();
    // Logged before the tool runs, so a request that reaches the Bridge is always on record, even if it never finishes.
    log('Tool $name received.');
    try {
      final out = await tools.call(name, args, caller: caller);
      observer?.call('tool', {
        'tool': _clip(name, 60),
        'outcome': 'ok',
        'ms': sw.elapsedMilliseconds,
        if (out.structured['execution_id'] is String)
          'execution_id': out.structured['execution_id'],
        if (out.structured['project'] is String)
          'project': out.structured['project'],
        ..._routeArgs(args, out.structured),
        ..._who(caller),
      });
      log(
        'Tool $name ok (${sw.elapsedMilliseconds} ms, '
        '${out.text.length} chars).',
      );
      return {
        'content': [
          {'type': 'text', 'text': out.text},
        ],
        'structuredContent': out.structured,
        'isError': false,
      };
    } on ToolError catch (e) {
      observer?.call('tool', {
        'tool': _clip(name, 60),
        'outcome': 'tool_error',
        'ms': sw.elapsedMilliseconds,
        ..._who(caller),
      });
      log('Tool $name rejected: ${e.message}');
      return {
        'content': [
          {'type': 'text', 'text': e.message},
        ],
        if (e.data != null) 'structuredContent': e.data,
        'isError': true,
      };
    } on ArgumentError catch (e, st) {
      // Tools raise ArgumentError for input the caller can correct (a refused package, a bad identifier). That is a
      // validation failure, not an internal fault: say what was refused, under a reference matched to the log.
      final reference = logValidationFailure('tool $name', e, st);
      try {
        observer?.call('tool', {
          'tool': _clip(name, 60),
          'outcome': 'validation_error',
          'reference': reference,
          'ms': sw.elapsedMilliseconds,
          ..._who(caller),
        });
      } catch (observed, observedStack) {
        log('Activity record for [$reference] failed: $observed\n$observedStack');
      }
      final detail = sanitizeError(StateError('${e.message ?? e}'), max: 400).replaceFirst('StateError: ', '');
      return {
        'content': [
          {'type': 'text', 'text': 'Validation failed in $name (reference $reference): $detail Nothing was changed.'},
        ],
        'structuredContent': {
          'error': {'kind': 'validation', 'reference': reference, 'tool': _clip(name, 60)},
        },
        'isError': true,
      };
    } catch (e, st) {
      final reference = logInternalFailure('tool $name', e, st);
      try {
        observer?.call('tool', {
          'tool': _clip(name, 60),
          'outcome': 'internal_error',
          'reference': reference,
          'ms': sw.elapsedMilliseconds,
          ..._who(caller),
        });
      } catch (observed, observedStack) {
        log('Activity record for [$reference] failed: $observed\n$observedStack');
      }
      // Sanitized for the caller; the full exception and stack trace are in the server log under the same reference.
      return {
        'content': [
          {
            'type': 'text',
            'text':
                'The Bridge hit an internal error while running $name (reference $reference). '
                'Nothing was changed by this diagnostic. ${sanitizeError(e)}',
          },
        ],
        'structuredContent': {
          'error': {
            'reference': reference,
            'tool': _clip(name, 60),
            'type': '${e.runtimeType}',
          },
        },
        'isError': true,
      };
    }
  }

  static Map<String, Object?> _result(Object? id, Object? result) => {
    'jsonrpc': '2.0',
    'id': id,
    'result': result,
  };

  static Map<String, Object?> _error(
    Object? id,
    int code,
    String message, [
    Map<String, Object?>? data,
  ]) => {
    'jsonrpc': '2.0',
    'id': id,
    'error': {'code': code, 'message': message, 'data': ?data},
  };
}

String _clip(String s, int n) => s.length <= n ? s : s.substring(0, n);

/// The identifiers that show which route acted (the declared handoff
/// source, the event, the predecessor, the decision and the answered
/// action), for the audit log. Identifiers only: never prompts or notes.
Map<String, Object?> _routeArgs(
  Map<String, Object?> args,
  Map<String, Object?> structured,
) {
  String? id(Object? v) => v is String ? _clip(v, 80) : null;
  return {
    'source': ?id(args['source']),
    'event_id': ?id(args['event_id']),
    'follows_execution_id': ?id(args['follows_execution_id']),
    'status': ?id(args['status']),
    'action': ?id(structured['action']),
    'duplicate': ?(structured['duplicate'] is bool
        ? structured['duplicate']
        : null),
  };
}
