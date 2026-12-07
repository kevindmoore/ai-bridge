import 'dart:convert';

import '../claude/transcript.dart'
    show
        canonicalAgyToolName,
        isAgyPermissionDenial,
        parseAgyCommandExitCode,
        unwrapAgyCommandOutput;
import '../review/bridge_constants.dart';
import '../security/redact.dart';
import 'monitor_classify.dart';
import 'monitor_event_model.dart';
import 'monitor_outcomes.dart';

export 'monitor_event_model.dart';

class _Pending {
  _Pending(this.tool, this.input, this.ts, this.cat, this.target);
  final String tool;
  final Map input;
  final String? ts, cat, target;
}

/// Stateful parser for one execution's stream (tool results are matched to
/// their tool calls). Feed it lines in file order.
class EventParser {
  EventParser({required this.projectRoot, this.extraTests = const []});

  final String projectRoot;
  final List<RegExp> extraTests;
  final Map<String, _Pending> _pending = {};
  final Set<String> _agyToolStarted = {};
  final Map<int, StringBuffer> _agyTextByStep = {};
  // Tool calls Claude Code's own permission layer refused (a `permission_denied`
  // system record names the call); they never ran.
  final Set<String> _refused = {};
  int malformedLines = 0;

  /// The shell's directory (project-relative; '.' is the root) as Claude Code's persistent shell has it after the
  /// commands seen so far, or null once it cannot be known. An analyzer's directory is resolved from this.
  String? _shellDir = '.';

  /// Tool calls still waiting for a result, by tool_use id.
  Iterable<String> get pendingIds => _pending.keys;

  List<MonitorEvent> parseLine(String line, int lineNo) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return const [];
    final Object? d;
    try {
      d = jsonDecode(trimmed);
    } on FormatException {
      malformedLines++;
      return const [];
    }
    if (d is! Map) return const [];
    final out = <MonitorEvent>[];
    int seq() => lineNo * seqPerLine + out.length;
    if (d.containsKey('event')) {
      _parseAgyEvent(d, lineNo, out, seq);
      return out;
    }
    final ts = d['timestamp'] as String?;
    final parent = d['parent_tool_use_id'] as String?;
    final agent = parent == null
        ? null
        : (d['subagent_type'] as String? ?? 'subagent');
    switch ((d['type'], d['subtype'])) {
      case ('system', 'init'):
        out.add(
          MonitorEvent(
            seq: seq(),
            kind: 'session',
            title: 'Claude Code session started',
            target: d['model'] as String?,
            // How Claude Code authenticated: "none" = subscription login.
            status: 'auth:${d['apiKeySource'] ?? 'none'}',
            detail:
                'Model ${d['model']}, permission mode '
                '${d['permissionMode']}, Claude Code ${d['claude_code_version']}',
          ),
        );
      case ('system', 'permission_denied'):
        final refusedId = d['tool_use_id'];
        if (refusedId is String) _refused.add(refusedId);
      case ('system', 'task_started'):
        out.add(
          MonitorEvent(
            seq: seq(),
            kind: 'subagent',
            title: 'Subagent started',
            cat: 'agent',
            target: clip(
              '${d['description'] ?? d['subagent_type'] ?? ''}',
              200,
            ),
            agent: d['subagent_type'] as String?,
            status: 'running',
            ref: d['tool_use_id'] as String?,
          ),
        );
      case ('system', 'task_progress'):
        // Not shown as log rows; feeds the subagent panel and activity.
        out.add(
          MonitorEvent(
            seq: seq(),
            kind: 'progress',
            title: clip(redact('${d['description'] ?? ''}'), 200),
            agent: d['subagent_type'] as String?,
            ref: d['tool_use_id'] as String?,
            tool: d['last_tool_name'] as String?,
          ),
        );
      case ('system', 'task_notification'):
        out.add(
          MonitorEvent(
            seq: seq(),
            kind: 'subagent',
            title: 'Subagent ${d['status'] ?? 'finished'}',
            cat: 'agent',
            target: clip(redact('${d['summary'] ?? ''}'), 200),
            status: d['status'] == 'completed'
                ? 'ok'
                : d['status'] == 'stopped'
                ? 'cancelled'
                : 'error',
            ref: d['tool_use_id'] as String?,
          ),
        );
      case ('assistant', _):
        _assistant(d, ts, agent, parent, out, seq);
      case ('user', _):
        _results(d, ts, agent, parent, out, seq);
      case ('result', _):
        final ok = d['subtype'] == 'success' && d['is_error'] != true;
        out.add(
          MonitorEvent(
            seq: seq(),
            kind: 'final',
            title: ok
                ? 'Agent turn complete'
                : 'Agent turn ended with an error',
            status: ok ? 'ok' : 'error',
            detail: clip(redact('${d['result'] ?? ''}'), detailLimit),
            target: 'turns ${d['num_turns'] ?? '?'}',
          ),
        );
    }
    return out;
  }

  void _parseAgyEvent(
    Map d,
    int lineNo,
    List<MonitorEvent> out,
    int Function() seq,
  ) {
    final event = d['event'];
    final ts = d['timestamp'] as String?;
    if (event == 'init') {
      final init = d['init'] is Map ? d['init'] as Map : const {};
      final model =
          init['model'] is String && (init['model'] as String).trim().isNotEmpty
          ? (init['model'] as String).trim()
          : AgentIds.unverifiedModel;
      out.add(
        MonitorEvent(
          seq: seq(),
          ts: ts,
          kind: 'session',
          title: 'AGY session started',
          target: model,
          status: 'auth:none',
          detail:
              'Model $model, permission mode '
              '${init['permission_mode'] ?? 'unknown'}',
        ),
      );
      return;
    }
    if (event == 'step_update') {
      final step = d['step_update'];
      if (step is! Map) return;
      final stepType = step['step_type'] as String?;
      final state = step['state'] as String?;
      final stepIdx = step['step_index'] is int
          ? step['step_index'] as int
          : lineNo;
      if (stepType == 'agent_response') {
        final delta = step['text_delta'] as String?;
        if (delta != null && delta.isNotEmpty) {
          _agyTextByStep.putIfAbsent(stepIdx, StringBuffer.new).write(delta);
        }
        if (state == 'DONE') {
          final text = (_agyTextByStep.remove(stepIdx)?.toString() ?? '').trim();
          if (text.isNotEmpty) {
            out.add(
              MonitorEvent(
                seq: seq(),
                ts: ts,
                kind: 'message',
                title: 'AGY',
                detail: clip(redact(text), detailLimit),
              ),
            );
          }
        }
        return;
      }
      if (stepType == 'tool') {
        final info = step['tool_info'] is Map
            ? step['tool_info'] as Map
            : const {};
        final rawName =
            step['tool_name'] as String? ??
            info['name'] as String? ??
            'unknown';
        final tool = canonicalAgyToolName(rawName);
        final params = info['parameters'] is Map
            ? info['parameters'] as Map
            : const {};
        final input = _normalizeAgyToolInput(tool, params);
        final cat = toolCategory(tool, input, extraTests);
        final target = _target(tool, input);
        final id = 'agy_step_$stepIdx';
        if (_agyToolStarted.add(id)) {
          _pending[id] = _Pending(tool, input, ts, cat, target);
          out.add(
            MonitorEvent(
              seq: seq(),
              ts: ts,
              kind: 'tool',
              title: describeActivity(tool, input, target, extraTests),
              cat: cat,
              tool: tool,
              target: target,
              status: 'running',
              id: id,
              detail: _inputDetail(tool, input),
            ),
          );
        }
        if (state == 'DONE' || state == 'ERROR') {
          final p = _pending.remove(id);
          final rawOut = info['output'] as String? ?? '';
          final errMap = info['error'] is Map ? info['error'] as Map : null;
          final errMsg = errMap?['message'] as String?;
          final exitCode = parseAgyCommandExitCode(rawOut);
          final unwrapped = unwrapAgyCommandOutput(rawOut);
          final text = [
            if (unwrapped.isNotEmpty) unwrapped,
            if (errMsg != null && errMsg.isNotEmpty) errMsg,
          ].join('\n');
          final isError =
              state == 'ERROR' || (exitCode != null && exitCode != 0);
          final denied =
              state == 'ERROR' &&
              isAgyPermissionDenial('$rawOut\n${errMsg ?? ''}');
          ValidationOutcome? outcome;
          if (p != null && p.tool == 'Bash') {
            final cmd = '${p.input['command'] ?? ''}';
            final kind = validationKind(cmd, extraTests);
            if (kind != null && !denied) {
              outcome = validationOutcome(
                kind,
                cmd,
                text,
                isError: isError,
                interrupted: false,
                startCwd: _shellDir,
                projectRoot: projectRoot,
              );
            }
            if (!denied) {
              _shellDir = cmd.contains(RegExp(r'(?:^|[;\n&|(])\s*cd\b'))
                  ? shellCwdAfter(cmd, _shellDir, projectRoot: projectRoot)
                  : _shellDir;
              _shellDir =
                  shellCwdResetTo(text, projectRoot: projectRoot) ?? _shellDir;
            }
          }
          final durSec = step['duration_seconds'];
          out.add(
            MonitorEvent(
              seq: seq(),
              ts: ts,
              kind: 'result',
              title: denied
                  ? 'Permission denied'
                  : (isError
                        ? '${p?.tool ?? tool} failed'
                        : '${p?.tool ?? tool} finished'),
              cat: p?.cat ?? cat,
              tool: p?.tool ?? tool,
              target: p?.target ?? target,
              status: denied ? 'denied' : (isError ? 'error' : 'ok'),
              ref: id,
              outputChars: text.length,
              exitCode: (p?.tool ?? tool) != 'Bash' || denied
                  ? null
                  : (exitCode ?? (isError ? 1 : 0)),
              durMs: durSec is num ? (durSec * 1000).round() : null,
              outcome: outcome,
              detail: (p?.tool ?? tool) == 'Read' && !isError
                  ? '${'\n'.allMatches(text).length + 1} lines read'
                  : tailOf(redact(text), detailLimit),
            ),
          );
        }
      }
      return;
    }
    if (event == 'result') {
      final r = d['result'] is Map ? d['result'] as Map : const {};
      final ok = r['status'] == 'SUCCESS';
      out.add(
        MonitorEvent(
          seq: seq(),
          ts: ts,
          kind: 'final',
          title: ok ? 'AGY turn complete' : 'AGY turn ended with an error',
          status: ok ? 'ok' : 'error',
          detail: clip(redact('${r['response'] ?? ''}'), detailLimit),
          target: 'turns ${r['num_turns'] ?? '?'}',
        ),
      );
    }
  }

  Map<String, Object?> _normalizeAgyToolInput(String tool, Map params) {
    final path =
        params['Path'] ??
        params['TargetFile'] ??
        params['file_path'] ??
        params['notebook_path'];
    if (tool == 'Bash') {
      return {
        'command': params['CommandLine'] ?? params['command'] ?? '',
        if (params['toolSummary'] != null) 'description': params['toolSummary'],
        if (params['description'] != null) 'description': params['description'],
      };
    }
    if (tool == 'Edit') {
      return {
        'file_path': ?path,
        'old_string': params['Target'] ?? params['TargetContent'] ?? '',
        'new_string':
            params['Replacement'] ?? params['ReplacementContent'] ?? '',
      };
    }
    if (tool == 'MultiEdit') {
      final chunks = (params['ReplacementChunks'] as List?) ?? const [];
      return {
        'file_path': ?path,
        'edits': [
          for (final c in chunks.whereType<Map>())
            {
              'old_string': c['TargetContent'] ?? c['Target'] ?? '',
              'new_string': c['ReplacementContent'] ?? c['Replacement'] ?? '',
            },
        ],
      };
    }
    if (tool == 'Write') {
      return {
        'file_path': ?path,
        'content': params['Content'] ?? params['CodeContent'] ?? '',
      };
    }
    if (tool == 'Read') {
      return {'file_path': ?path};
    }
    if (tool == 'Grep' || tool == 'Glob' || tool == 'LS') {
      return {
        if (params['Query'] != null || params['Pattern'] != null)
          'pattern': params['Query'] ?? params['Pattern'],
        if (params['SearchPath'] != null ||
            params['SearchDirectory'] != null ||
            params['DirectoryPath'] != null)
          'path':
              params['SearchPath'] ??
              params['SearchDirectory'] ??
              params['DirectoryPath'],
      };
    }
    if (tool == 'Agent') {
      return {
        if (params['Prompt'] != null) 'prompt': params['Prompt'],
        if (params['Role'] != null || params['TypeName'] != null)
          'description': params['Role'] ?? params['TypeName'],
      };
    }
    return Map<String, Object?>.from(params);
  }

  void _assistant(
    Map d,
    String? ts,
    String? agent,
    String? parent,
    List<MonitorEvent> out,
    int Function() seq,
  ) {
    final content = (d['message'] as Map?)?['content'];
    if (content is! List) return;
    for (final b in content.whereType<Map>()) {
      if (b['type'] == 'text') {
        final text = '${b['text'] ?? ''}'.trim();
        if (text.isEmpty) continue;
        out.add(
          MonitorEvent(
            seq: seq(),
            ts: ts,
            kind: 'message',
            title: agent == null ? 'Agent' : 'Subagent message',
            agent: agent,
            parent: parent,
            detail: clip(redact(text), detailLimit),
          ),
        );
      } else if (b['type'] == 'tool_use') {
        final tool = '${b['name']}';
        final input = (b['input'] as Map?) ?? const {};
        final cat = toolCategory(tool, input, extraTests);
        final target = _target(tool, input);
        final id = b['id'] as String?;
        if (id != null) _pending[id] = _Pending(tool, input, ts, cat, target);
        out.add(
          MonitorEvent(
            seq: seq(),
            ts: ts,
            kind: 'tool',
            title: describeActivity(tool, input, target, extraTests),
            cat: cat,
            tool: tool,
            target: target,
            status: 'running',
            agent: agent,
            parent: parent,
            id: id,
            detail: _inputDetail(tool, input),
          ),
        );
      }
    }
  }

  void _results(
    Map d,
    String? ts,
    String? agent,
    String? parent,
    List<MonitorEvent> out,
    int Function() seq,
  ) {
    final content = (d['message'] as Map?)?['content'];
    if (content is! List) return;
    final meta = {
      for (final m in (d['tool_result_meta'] as List?) ?? const [])
        if (m is Map) m['id']: m['permission_decision'],
    };
    for (final b in content.whereType<Map>()) {
      if (b['type'] != 'tool_result') continue;
      final id = b['tool_use_id'] as String?;
      final p = _pending.remove(id);
      final text = resultText(b['content']);
      final isError = b['is_error'] == true;
      final decision = meta[id];
      final denied =
          (decision is Map && decision['decision'] == 'deny') ||
          (id != null && _refused.contains(id)) ||
          (isError &&
              RegExp(
                r'Permission to use .* (has been|was) denied|permission denied by|Permission for this \w+ was denied',
                caseSensitive: false,
              ).hasMatch(text));
      final extra = d['tool_use_result'];
      final interrupted = extra is Map && extra['interrupted'] == true;
      ValidationOutcome? outcome;
      if (p != null && p.tool == 'Bash') {
        final kind = validationKind('${p.input['command'] ?? ''}', extraTests);
        if (kind != null && !denied) {
          outcome = validationOutcome(
            kind,
            '${p.input['command']}',
            text,
            isError: isError,
            interrupted: interrupted,
            startCwd: _shellDir,
            projectRoot: projectRoot,
          );
        }
      }
      if (p != null && p.tool == 'Bash' && !denied) {
        final code = '${p.input['command'] ?? ''}';
        _shellDir = code.contains(RegExp(r'(?:^|[;\n&|(])\s*cd\b'))
            ? shellCwdAfter(code, _shellDir, projectRoot: projectRoot)
            : _shellDir;
        // The tool's own report of where the shell is now. A directory the Bridge could not follow (`cd ~/x`, a variable)
        // is known again when the tool states that the shell was reset; a stated reset is read, never assumed.
        _shellDir = shellCwdResetTo(text, projectRoot: projectRoot) ?? _shellDir;
      }
      final started = DateTime.tryParse(p?.ts ?? '');
      final ended = DateTime.tryParse(ts ?? '');
      out.add(
        MonitorEvent(
          seq: seq(),
          ts: ts,
          kind: 'result',
          title: denied
              ? 'Permission denied'
              : (isError
                    ? '${p?.tool ?? 'Tool'} failed'
                    : '${p?.tool ?? 'Tool'} finished'),
          cat: p?.cat,
          tool: p?.tool,
          target: p?.target,
          status: denied ? 'denied' : (isError ? 'error' : 'ok'),
          agent: agent,
          parent: parent,
          ref: id,
          outputChars: text.length,
          exitCode: p?.tool != 'Bash' || denied || interrupted
              ? null
              : (!isError
                    ? 0
                    : int.tryParse(
                        RegExp(r'^Exit code (\d+)').firstMatch(text)?[1] ?? '',
                      )),
          durMs: started != null && ended != null
              ? ended.difference(started).inMilliseconds
              : null,
          outcome: outcome,
          // File contents returned by Read are not shipped to the browser.
          detail: p?.tool == 'Read' && !isError
              ? '${'\n'.allMatches(text).length + 1} lines read'
              : tailOf(redact(text), detailLimit),
        ),
      );
    }
  }

  String? _target(String tool, Map input) {
    final path = input['file_path'] ?? input['notebook_path'] ?? input['path'];
    if (path is String) return relativize(path);
    if (tool == 'Bash') return clip(redact('${input['command'] ?? ''}'), 600);
    for (final k in ['pattern', 'description', 'url', 'query']) {
      if (input[k] is String) return clip(redact(input[k] as String), 300);
    }
    return null;
  }

  String? _inputDetail(String tool, Map input) {
    if (tool == 'Edit' || tool == 'MultiEdit') {
      final edits = tool == 'MultiEdit'
          ? ((input['edits'] as List?) ?? const []).whereType<Map>()
          : [input];
      final buf = StringBuffer();
      for (final e in edits) {
        buf
          ..writeln('- ${clip('${e['old_string'] ?? ''}', 800)}')
          ..writeln('+ ${clip('${e['new_string'] ?? ''}', 800)}');
      }
      return clip(redact(buf.toString()), detailLimit);
    }
    if (tool == 'Write') {
      final c = '${input['content'] ?? ''}';
      return '${'\n'.allMatches(c).length + 1} lines written';
    }
    if (tool == 'Bash' && input['description'] is String) {
      return clip(redact(input['description'] as String), 300);
    }
    if (tool == 'Agent' || tool == 'Task') {
      return clip(redact('${input['prompt'] ?? ''}'), 1200);
    }
    return null;
  }

  /// Project paths become relative; other home paths are shown with `~`.
  String relativize(String path) {
    if (path.startsWith('$projectRoot/')) {
      return path.substring(projectRoot.length + 1);
    }
    final home = RegExp(r'^/Users/[^/]+/');
    return path.replaceFirst(home, '~/');
  }
}
