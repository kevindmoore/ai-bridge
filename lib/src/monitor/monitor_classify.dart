/// Classifies Claude Code tool calls for the dashboard: category, a plain
/// description of the activity, and validation-command outcomes parsed from
/// real output. Nothing here guesses: unknown stays unknown.
library;

/// A tool in command position: start of the command or after `;`, `&&`,
/// `|`, `(`, optionally behind `time`, `timeout N` or `VAR=value`.
const _cmdStart =
    r'(?:^|[;&|(\n]\s*|\btime\s+|\btimeout\s+\d+\s+)(?:[A-Za-z_][A-Za-z0-9_]*=\S*\s+)*';

const _dartOrFlutterBin =
    r'(?:fvm\s+)?(?:\S*/)?(?:flutter|dart)(?:\s+(?:--packages(?:=\S+|\s+\S+)|--enable-experiment=\S+))*';

final _testCmd = RegExp(
  '$_cmdStart'
  '(?:$_dartOrFlutterBin\\s+(?:test|drive)\\b'
  '|$_dartOrFlutterBin\\s+run\\s+test\\b'
  '|$_dartOrFlutterBin\\s+(?:run\\s+)?(?:\\S*/)?test/\\S*_test\\.dart\\b'
  r'|(?:\S*/)?bridge_test\s+(?:run|expect-fail)\b'
  r'|(?:\S*/)?pytest\b|python3?\s+-m\s+(?:pytest|unittest)\b'
  r'|(?:npm|pnpm|yarn)\s+(?:run\s+)?test\b|go\s+test\b|cargo\s+test\b'
  r'|swift\s+test\b|xcodebuild\b[^;&|]*\btest\b)',
);
final _analyzeCmd = RegExp(
  '$_cmdStart$_dartOrFlutterBin\\s+(?:analyze\\b|(?:run\\s+)?(?:\\S*/)?tool/check_[A-Za-z0-9_]+\\.dart\\b)',
);
// `dart format` only checks something with --set-exit-if-changed or
// --output=none; otherwise it rewrites files (an edit, not a check).
final _formatCheckCmd = RegExp(
  '$_cmdStart$_dartOrFlutterBin\\s+format\\b[^;&|]*'
  '(?:--set-exit-if-changed|--output[= ]none|-o\\s*none)',
);
final _buildCmd = RegExp(
  '$_cmdStart$_dartOrFlutterBin\\s+(?:build|compile)\\b'
  '|$_cmdStart(?:\\./)?gradlew?\\b[^;&|]*\\bassemble',
);

/// 'test', 'analyze', 'format', 'build' or null for an ordinary command.
String? validationKind(String command, [List<RegExp> extraTests = const []]) {
  // Tests win when one command runs several checks (`dart test; dart analyze`).
  if (_testCmd.hasMatch(command) ||
      extraTests.any((p) => p.hasMatch(command))) {
    return 'test';
  }
  if (_analyzeCmd.hasMatch(command)) return 'analyze';
  if (_formatCheckCmd.hasMatch(command)) return 'format';
  if (_buildCmd.hasMatch(command)) return 'build';
  return null;
}

const _editTools = {'Edit', 'MultiEdit', 'Write', 'NotebookEdit'};

/// Dashboard category for a tool call.
String toolCategory(
  String tool,
  Map input, [
  List<RegExp> extraTests = const [],
]) {
  if (tool == 'Bash') {
    final kind = validationKind('${input['command'] ?? ''}', extraTests);
    return switch (kind) {
      null => 'bash',
      'test' => 'test',
      'build' => 'build',
      _ => 'validate',
    };
  }
  if (tool == 'Read') return 'read';
  if (_editTools.contains(tool)) return 'edit';
  if (tool == 'Grep' || tool == 'Glob' || tool == 'LS') return 'search';
  if (tool == 'Agent' || tool == 'Task' || tool == 'SubagentHandback') {
    return 'agent';
  }
  if (tool == 'WebFetch' || tool == 'WebSearch') return 'web';
  return 'other';
}

/// What a tool call is doing, phrased for the "current activity" panel.
String describeActivity(
  String tool,
  Map input,
  String? target, [
  List<RegExp> extraTests = const [],
]) {
  final file = target ?? '';
  final lower = file.toLowerCase();
  final base = lower.split('/').last;
  if (tool == 'Read') {
    if (base == 'status.md') return 'Reading STATUS.md';
    if (lower.endsWith('.sql')) return 'Inspecting SQL';
    return 'Reading a project file';
  }
  if (_editTools.contains(tool)) {
    if (base == 'status.md') return 'Updating STATUS.md';
    if (lower.endsWith('.dart')) return 'Editing Dart code';
    if (lower.endsWith('.py')) return 'Editing Python code';
    if (lower.endsWith('.sql')) return 'Editing SQL';
    if (lower.endsWith('.md')) return 'Editing documentation';
    return tool == 'Write' ? 'Writing a file' : 'Editing a file';
  }
  if (tool == 'Bash') {
    final cmd = '${input['command'] ?? ''}';
    switch (validationKind(cmd, extraTests)) {
      case 'analyze':
        if (RegExp(r'\btool/check_[A-Za-z0-9_]+\.dart\b').hasMatch(cmd)) {
          return 'Running standalone guard check';
        }
        return 'Running static analysis';
      case 'format':
        return 'Checking formatting';
      case 'build':
        return 'Building';
      case 'test':
        if (RegExp(r'\bflutter\s+(test|drive)').hasMatch(cmd)) {
          return 'Running Flutter tests';
        }
        if (RegExp(r'\bdart\s+(run\s+)?test\b').hasMatch(cmd)) {
          return 'Running Dart tests';
        }
        if (RegExp(r'\bdart\b.*\btest/\S*_test\.dart\b').hasMatch(cmd)) {
          return 'Running standalone Dart checks';
        }
        if (RegExp(r'pytest|unittest').hasMatch(cmd)) {
          return 'Running Python tests';
        }
        return 'Running tests';
    }
    if (RegExp(
      r'\bpsql\b|\.sql\b|\bsupabase\b',
      caseSensitive: false,
    ).hasMatch(cmd)) {
      return 'Running a database command';
    }
    if (RegExp(r'^\s*git\s').hasMatch(cmd)) return 'Running git';
    return 'Running a shell command';
  }
  if (tool == 'Grep' || tool == 'Glob') return 'Searching the code';
  if (tool == 'Agent' || tool == 'Task') return 'Starting a subagent';
  if (tool == 'SubagentHandback') return 'Subagent reporting back';
  if (tool == 'WebFetch' || tool == 'WebSearch') return 'Looking something up';
  if (tool == 'TodoWrite') return 'Updating its task list';
  if (tool == 'ScheduleWakeup') {
    return 'Scheduling a wake-up to check background work';
  }
  if (tool == 'Monitor') return 'Waiting on background work';
  return 'Using $tool';
}

/// Coarse phase of work, inferred from the tool category of a real event.
String? phaseOf(String? category) => switch (category) {
  'read' || 'search' || 'web' => 'Investigation',
  'edit' => 'Code editing',
  'build' => 'Build',
  'test' || 'validate' => 'Testing & checks',
  'agent' => 'Delegated to subagent',
  _ => null,
};
