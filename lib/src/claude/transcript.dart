import 'dart:convert';

import '../review/bridge_constants.dart';
import '../security/redact.dart';

/// Commands whose results count as test evidence when they appear in Claude
/// Code's transcript. The tool must be in command position (start of the
/// command or after `;`, `&&`, `|`, `(`), so `cat foo.dart test/x` is not
/// mistaken for `dart test`.
final testCommandPattern = RegExp(
  r'(?:^|[;&|(\n]\s*|\btime\s+|\btimeout\s+\d+\s+)(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*'
  r'(?:(?:fvm\s+)?(?:\S*/)?(?:flutter|dart)(?:\s+(?:--packages(?:=\S+|\s+\S+)|--enable-experiment=\S+))*\s+(?:(?:test|analyze|drive)\b|run\s+test\b|(?:run\s+)?(?:\S*/)?test/\S*_test\.dart\b|(?:run\s+)?(?:\S*/)?tool/check_[A-Za-z0-9_]+\.dart\b)'
  r'|(?:\S*/)?pytest\b|python3?\s+-m\s+(?:pytest|unittest)\b'
  r'|(?:npm|pnpm|yarn)\s+(?:run\s+)?test\b'
  r'|go\s+test\b|cargo\s+test\b|swift\s+test\b'
  r'|xcodebuild\b[^;&|]*\btest\b|(?:\./)?gradlew?\b[^;&|]*\btest\b)',
);

class ObservedCommand {
  ObservedCommand(this.id, this.command, this.description);
  final String id;
  final String command;
  final String? description;
  bool? isError;
  String? outputTail;
  bool isTestWith(List<RegExp> extra) =>
      testCommandPattern.hasMatch(command) ||
      extra.any((p) => p.hasMatch(command));

  Map<String, Object?> toJson() => {
    'command': _clip(redact(command), 400),
    if (description != null) 'description': _clip(description!, 160),
    'result': isError == null
        ? 'no result recorded'
        : (isError! ? 'error/non-zero exit' : 'success'),
    if (outputTail != null) 'output_tail': outputTail,
  };
}

/// Incrementally digests Claude Code `--output-format stream-json` events.
class TranscriptSummary {
  TranscriptSummary({this.extraTestPatterns = const []});

  /// Project-specific test command patterns from the bridge config.
  final List<RegExp> extraTestPatterns;
  String? sessionId;
  String? model;
  String? permissionMode;

  /// Reported model or `'unverified'` when the CLI stream did not emit one.
  String get reportedModel =>
      model == null || model!.trim().isEmpty ? AgentIds.unverifiedModel : model!;

  /// From Claude Code's init event: how it authenticated (null or "none"
  /// means no API key, i.e. the subscription login).
  bool initSeen = false;
  String? apiKeySource;
  int eventCount = 0;
  int malformedLines = 0;
  int toolCalls = 0;
  final Map<String, int> toolCounts = {};
  final List<ObservedCommand> commands = [];
  final Map<String, ObservedCommand> _pending = {};
  final Set<String> _agySeenToolSteps = {};
  final List<Object?> _agyPermissionDenials = [];
  final StringBuffer _agyResponseBuffer = StringBuffer();
  final Set<String> filesEdited = {};
  final List<String> recentActivity = [];
  String? lastAssistantText;
  DateTime? lastEventAt;

  /// The final `result` event, when Claude Code or AGY produced one.
  Map<String, dynamic>? result;

  void addLine(String line) {
    final trimmed = line.trim();
    if (trimmed.isEmpty) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(trimmed);
    } on FormatException {
      malformedLines++;
      return;
    }
    if (decoded is! Map<String, dynamic>) return;
    eventCount++;
    lastEventAt = DateTime.now().toUtc();
    if (decoded.containsKey('event')) {
      _addAgyEvent(decoded);
      return;
    }
    final type = decoded['type'];
    final subtype = decoded['subtype'];
    if (type == 'system' && subtype == 'init') {
      sessionId = decoded['session_id'] as String? ?? sessionId;
      model = decoded['model'] as String?;
      permissionMode = decoded['permissionMode'] as String?;
      initSeen = true;
      apiKeySource = decoded['apiKeySource'] as String?;
    } else if (type == 'system' && subtype == 'task_summary') {
      final detail = decoded['detail'];
      if (detail is String && detail.isNotEmpty && detail != 'None') {
        _activity('Progress: $detail');
      }
    } else if (type == 'assistant') {
      _assistant(decoded['message']);
    } else if (type == 'user') {
      _toolResults(decoded['message']);
    } else if (type == 'result') {
      result = decoded;
      sessionId = decoded['session_id'] as String? ?? sessionId;
    }
  }

  void _addAgyEvent(Map<String, dynamic> decoded) {
    final event = decoded['event'];
    if (event == 'init') {
      sessionId = decoded['conversation_id'] as String? ?? sessionId;
      final init = decoded['init'];
      if (init is Map) {
        permissionMode = init['permission_mode'] as String? ?? permissionMode;
        final reported = init['model'] as String?;
        if (reported != null && reported.trim().isNotEmpty) {
          model = reported.trim();
        }
      }
      initSeen = true;
      apiKeySource ??= 'none';
      return;
    }
    if (event == 'step_update') {
      final step = decoded['step_update'];
      if (step is! Map) return;
      sessionId = step['conversation_id'] as String? ?? sessionId;
      final stepType = step['step_type'] as String?;
      final state = step['state'] as String?;
      final stepIndex = step['step_index'];
      final id = 'agy_step_${stepIndex ?? eventCount}';
      if (stepType == 'agent_response') {
        final delta = step['text_delta'] as String?;
        if (delta != null && delta.isNotEmpty) {
          _agyResponseBuffer.write(delta);
          final text = _agyResponseBuffer.toString().trim();
          if (text.isNotEmpty) lastAssistantText = text;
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
        final canonical = canonicalAgyToolName(rawName);
        final params = info['parameters'] is Map
            ? info['parameters'] as Map
            : const {};
        final path =
            (params['Path'] ??
                    params['TargetFile'] ??
                    params['file_path'] ??
                    params['notebook_path'])
                as String?;
        if (_agySeenToolSteps.add(id)) {
          toolCalls++;
          toolCounts[canonical] = (toolCounts[canonical] ?? 0) + 1;
          if (path != null &&
              const {
                'Edit',
                'Write',
                'MultiEdit',
                'NotebookEdit',
              }.contains(canonical)) {
            filesEdited.add(path);
          }
          if (canonical == 'Bash') {
            final cmdText =
                (params['CommandLine'] ?? params['command'] ?? '') as String;
            final desc =
                (params['toolSummary'] ?? params['description']) as String?;
            if (cmdText.isNotEmpty) {
              final c = ObservedCommand(id, cmdText, desc);
              commands.add(c);
              _pending[id] = c;
              _activity('Bash: ${_clip(redact(c.command), 160)}');
            }
          } else {
            final target =
                path ??
                params['Query'] ??
                params['Pattern'] ??
                params['DirectoryPath'];
            _activity(
              target is String ? '$canonical: ${_clip(target, 160)}' : canonical,
            );
          }
        }
        if (state == 'DONE' || state == 'ERROR') {
          final rawOut = info['output'] as String? ?? '';
          final errMap = info['error'] is Map ? info['error'] as Map : null;
          final errMsg = errMap?['message'] as String?;
          final unwrapped = unwrapAgyCommandOutput(rawOut);
          final combined = [
            if (unwrapped.isNotEmpty) unwrapped,
            if (errMsg != null && errMsg.isNotEmpty) errMsg,
          ].join('\n');
          final cmd = _pending.remove(id);
          if (cmd != null) {
            final exitCode = parseAgyCommandExitCode(rawOut);
            cmd.isError =
                state == 'ERROR' || (exitCode != null && exitCode != 0);
            cmd.outputTail = _tail(redact(combined), 1500);
          }
          if (state == 'ERROR' && isAgyPermissionDenial('$rawOut\n${errMsg ?? ''}')) {
            final target =
                (params['CommandLine'] ??
                        params['command'] ??
                        path ??
                        params['Url'])
                    ?.toString();
            _agyPermissionDenials.add({
              'tool_name': canonical,
              if (target != null)
                'tool_input': canonical == 'Bash'
                    ? {'command': target}
                    : {'file_path': target},
              'reason': ?errMsg,
            });
          }
        }
      }
      return;
    }
    if (event == 'result') {
      final r = decoded['result'];
      if (r is! Map) return;
      sessionId = r['conversation_id'] as String? ?? sessionId;
      final status = r['status'] as String? ?? 'UNKNOWN';
      final response = r['response'] as String?;
      if (response != null && response.trim().isNotEmpty) {
        lastAssistantText = response.trim();
      }
      final denied = r['denied_actions'];
      if (denied is List && _agyPermissionDenials.isEmpty) {
        for (final d in denied.whereType<Map>()) {
          final name = (d['display_name'] ?? d['action'] ?? 'tool').toString();
          _agyPermissionDenials.add({'tool_name': canonicalAgyToolName(name)});
        }
      }
      final durationSec = r['duration_seconds'];
      result = {
        ...r,
        'subtype': status == 'SUCCESS' ? 'success' : status.toLowerCase(),
        'is_error': status != 'SUCCESS',
        'terminal_reason': r['finished_reason'] ?? status.toLowerCase(),
        'result': ?response,
        if (durationSec is num) 'duration_ms': (durationSec * 1000).round(),
      };
    }
  }

  void _assistant(Object? message) {
    if (message is! Map) return;
    final content = message['content'];
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map) continue;
      if (block['type'] == 'text') {
        final t = (block['text'] as String?)?.trim();
        if (t != null && t.isNotEmpty) lastAssistantText = t;
      } else if (block['type'] == 'tool_use') {
        toolCalls++;
        final name = block['name'] as String? ?? 'unknown';
        toolCounts[name] = (toolCounts[name] ?? 0) + 1;
        final input = block['input'];
        if (input is Map) {
          final path = input['file_path'] ?? input['notebook_path'];
          if (path is String &&
              const {
                'Edit',
                'Write',
                'MultiEdit',
                'NotebookEdit',
              }.contains(name)) {
            filesEdited.add(path);
          }
          if (name == 'Bash' && input['command'] is String) {
            final c = ObservedCommand(
              block['id'] as String? ?? '',
              input['command'] as String,
              input['description'] as String?,
            );
            commands.add(c);
            _pending[c.id] = c;
            _activity('Bash: ${_clip(redact(c.command), 160)}');
          } else {
            final target = path ?? input['pattern'] ?? input['description'];
            _activity(target is String ? '$name: ${_clip(target, 160)}' : name);
          }
        } else {
          _activity(name);
        }
      }
    }
  }

  void _toolResults(Object? message) {
    if (message is! Map) return;
    final content = message['content'];
    if (content is! List) return;
    for (final block in content) {
      if (block is! Map || block['type'] != 'tool_result') continue;
      final cmd = _pending.remove(block['tool_use_id']);
      if (cmd == null) continue;
      cmd.isError = block['is_error'] == true;
      cmd.outputTail = _tail(redact(_resultText(block['content'])), 1500);
    }
  }

  void _activity(String entry) {
    recentActivity.add('${DateTime.now().toUtc().toIso8601String()} $entry');
    if (recentActivity.length > 12) recentActivity.removeAt(0);
  }

  List<ObservedCommand> get testCommands =>
      commands.where((c) => c.isTestWith(extraTestPatterns)).toList();

  String? get finalResponse {
    final r = result?['result'];
    if (r is String && r.isNotEmpty) return r;
    return lastAssistantText;
  }

  List<Object?> get permissionDenials => [
    ...((result?['permission_denials'] as List?) ?? const []),
    ..._agyPermissionDenials,
  ];
}

/// Maps AGY's tool names to the canonical Bridge tool names used by the
/// Monitor and review classifiers.
String canonicalAgyToolName(String raw) => switch (raw) {
  'run_command' || 'RunCommand' => 'Bash',
  'read_file' || 'view_file' || 'ReadFile' => 'Read',
  'edit_file' || 'replace_file_content' || 'EditFile' => 'Edit',
  'multi_replace_file_content' => 'MultiEdit',
  'write_file' || 'write_to_file' || 'WriteFile' => 'Write',
  'grep_search' || 'GrepSearch' => 'Grep',
  'find_by_name' || 'FindByName' => 'Glob',
  'list_dir' || 'ListDir' => 'LS',
  'invoke_subagent' => 'Agent',
  'search_web' || 'read_url_content' => 'WebSearch',
  _ => raw,
};

final _agyExitCodeRe = RegExp(r'Command exited with code (-?\d+)\.');

/// Extracts the integer exit code from AGY's `run_command` tool output header,
/// or null if absent.
int? parseAgyCommandExitCode(String output) {
  final m = _agyExitCodeRe.firstMatch(output);
  if (m == null) return null;
  return int.tryParse(m.group(1)!);
}

/// Strips AGY's `Created At / Completed At / Command exited with code N.`
/// wrapper so downstream classifiers see the command's stdout/stderr.
String unwrapAgyCommandOutput(String output) {
  const marker = 'Command output:\n';
  final idx = output.indexOf(marker);
  if (idx >= 0) {
    return output.substring(idx + marker.length).trimRight();
  }
  if (output.contains('No output from the command.')) {
    return '';
  }
  return output;
}

/// True when an AGY tool error indicates a permission or sandbox refusal.
bool isAgyPermissionDenial(String text) => RegExp(
  r'permission check failed|denied permission|permission denied by policy|requires approval|nonWorkspaceFileAccessPolicy',
  caseSensitive: false,
).hasMatch(text);

String _resultText(Object? content) {
  if (content is String) return content;
  if (content is List) {
    return content
        .whereType<Map>()
        .map((b) => b['text'])
        .whereType<String>()
        .join('\n');
  }
  return '';
}

String _clip(String s, int n) => s.length <= n ? s : '${s.substring(0, n)}…';

String _tail(String s, int n) => s.length <= n
    ? s
    : '…[${s.length - n} earlier chars omitted]\n${s.substring(s.length - n)}';
