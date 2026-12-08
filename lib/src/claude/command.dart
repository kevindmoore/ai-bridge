import 'dart:convert';

import '../config.dart';
import '../execution/manager.dart' show checkpointMinutes;
import '../review/autonomy.dart' show autonomousRunPrompt, continuationPrompt;

/// Appended to Claude Code's system prompt for every bridge-launched run.
const bridgeSystemPrompt = '''
You are running non-interactively, launched by a local bridge on behalf of the
user's ChatGPT conversation, which assigns and evaluates engineering work.
Nobody can answer questions or approve prompts during this run.
- Complete the assignment as one coherent piece of work, then stop. Do not
  start unrelated work or loop on speculative fixes.
- Validate with real functional tests, not only compilation, and report the
  exact commands you ran and their outcomes.
- Update the project's status file as the project's own instructions require.
- If an action is denied by permissions, do not try to work around it or
  retry it another way. Exclude that operation, continue with the other
  independent safe work, and state exactly which authorization is needed.
- End with a concise summary: what changed, what was tested (with results),
  and what remains unresolved.''';

/// The short system prompt of a simple-governance project (replaces [bridgeSystemPrompt] and everything appended to it).
const simpleGovernanceSystemPrompt = '''
You are running non-interactively, launched by the local bridge; nobody can answer questions during this run.
- Do the assignment completely.
- Never push, deploy or publish; never delete anything outside the project workspace; never change credentials.
- End by reporting what you ran (exact commands), the results, and anything left undone.''';

/// Guidance for the bridge's change-aware test planner and runner.
String changeAwareTestingPrompt(String tool) =>
    '''
Change-aware testing is available; prefer it to re-running whole suites:
- `$tool plan` lists the tests your changes can affect, which earlier
  verified passes can be reused (byte-identical inputs) and the targeted
  analyze/format commands for the changed files.
- `$tool run --plan` (or `$tool run <test files>`) runs tests with a report
  the bridge verifies; it prints a compact summary and the failing tests.
- While implementing, batch related changes, then run only the smallest
  tests for the behavior you changed (`$tool run <test files>`). When the
  plan maps a shared change to many tests, run the directly related ones
  now and leave the broad set for the milestone checkpoint.
- If a test fails, reproduce and fix that test; do not restart a broad
  suite for it.
- Once per completed milestone (or when the plan says the impact cannot
  be traced), cover the whole suite with `$tool plan --all` then
  `$tool run --plan`: tests with a verified pass for byte-identical inputs
  are reused, the rest run. `$tool run --full` forces a fresh full run.
- Do not re-run a passing test whose inputs are unchanged; analyze/format
  only the changed files unless the plan says otherwise.
- Wait for long commands by running them in the background and waiting
  for their completion notice, not with shell polling loops; never start
  a duplicate of a test or evaluation that is already running.
- Report reused results as reused (with the execution they came from),
  never as tests you ran, and state which tests you intentionally did not
  repeat and why.
- A deliberate failure (a regression reproduction, a mutation check) is a
  negative control: name the test so it says "negative control" and run it
  with `$tool expect-fail <test file> --name <test name> --reason <text its
  failure message must contain>`, which confirms it fails for that reason.
  Prefer a parent test that asserts the rejection itself and passes. An
  ordinary failing run stays an unresolved failure however it is described.''';

/// The run's hard time limit and how its progress is preserved.
String timeLimitPrompt(int minutes) =>
    '''
This run has a hard time limit of $minutes minutes; the bridge stops it when
the limit is reached. Progress checkpoints are recorded automatically (at
${checkpointMinutes.where((m) => m < minutes).join(', ')} minutes). Work in resumable steps:
keep the project's status file current as milestones land, and prefer a
smaller verified result to an unfinished larger one. If the limit is
reached, your partial work and evidence are preserved and a corrective run
continues from them.''';

/// Shared bridge system prompt instructions appended to every bridge-launched
/// agent run.
String buildBridgeSystemPrompt(
  ProjectConfig project, {
  List<String>? filesystemReadPaths,
  List<String>? filesystemWritePaths,
  List<String>? allowedDomains,
  String? testTool,
  bool autonomous = false,
  Map<String, Object?>? continuation,
  int? timeLimitMinutes,
}) => project.governance == Governance.simple
    ? simpleGovernanceSystemPrompt
    : [
  bridgeSystemPrompt,
  [
    'Filesystem scope: work inside ${project.path}. Never scan the home '
        'directory, run global Spotlight searches, or inspect unrelated personal '
        'folders. For a required external path, report the exact path and '
        'purpose so the owner can configure narrow filesystem_read_paths. '
        'Additional read-only paths: ${filesystemReadPaths?.join(', ') ?? 'not configured; existing policy applies'}.',
    if (filesystemWritePaths != null && filesystemWritePaths.isNotEmpty)
      'Additional writable paths (caches/config): ${filesystemWritePaths.join(', ')}.',
    if (allowedDomains != null && allowedDomains.isNotEmpty)
      'Allowed package/network hosts: ${allowedDomains.join(', ')}.',
  ].join(' '),
  if (project.instructionFiles.isNotEmpty)
    'Project instructions to read and follow: '
        '${project.instructionFiles.join(', ')}.',
  if (project.appendSystemPrompt != null) project.appendSystemPrompt!,
  if (testTool != null) changeAwareTestingPrompt(testTool),
  if (timeLimitMinutes != null) timeLimitPrompt(timeLimitMinutes),
  if (autonomous) autonomousRunPrompt(),
  ?continuationPrompt(continuation),
].join('\n\n');

/// Builds the `claude` argument list for one bridge execution. The prompt is
/// supplied on stdin, never on the command line.
List<String> buildClaudeArgs(
  ProjectConfig project, {
  required String executionId,
  String? resumeSessionId,
  String? testTool,
  bool autonomous = false,
  Map<String, Object?>? continuation,
  int? timeLimitMinutes,
  String? modelOverride,
  String? effortOverride,
}) {
  final c = project.claude;
  if (!allowedPermissionModes.contains(c.permissionMode)) {
    throw StateError('Refusing permission mode ${c.permissionMode}.');
  }
  // Git's config files are readable inside the sandbox (git status needs
  // them); its plaintext credential stores never are, by either the Read
  // tool or a sandboxed shell.
  final gitConfig = c.filesystemReadPaths == null
      ? const <String>[]
      : gitConfigReadPaths();
  final gitCredentials = gitCredentialPaths();
  final settings = {
    'permissions': {
      'deny': [
        ...c.disallowedTools,
        for (final path in protectedPersonalPaths()) 'Read(/$path/**)',
        for (final path in gitCredentials) 'Read(/$path)',
        if (c.filesystemReadPaths != null)
          for (final path in c.filesystemReadPaths!) 'Edit(/$path/**)',
      ],
      if (c.filesystemReadPaths != null) 'blockReadsOutsideWorkingDirectories': true,
    },
    if (c.filesystemReadPaths != null) 'sandbox': {
      'enabled': true,
      'failIfUnavailable': true,
      'autoAllowBashIfSandboxed': false,
      'allowUnsandboxedCommands': false,
      'filesystem': {
        'denyRead': ['~/', ...protectedPersonalPaths(), ...gitCredentials],
        'allowRead': [project.path, ...c.filesystemReadPaths!, ...gitConfig],
        'denyWrite': [...c.filesystemReadPaths!, ...gitConfig],
      },
    },
  };
  final appended = buildBridgeSystemPrompt(
    project,
    filesystemReadPaths: c.filesystemReadPaths,
    testTool: testTool,
    autonomous: autonomous,
    continuation: continuation,
    timeLimitMinutes: timeLimitMinutes,
  );
  final model = modelOverride ?? c.model;
  final effort = effortOverride ?? c.effort;

  return [
    if (c.filesystemReadPaths != null)
      for (final path in c.filesystemReadPaths!) ...['--add-dir', path],
    '-p',
    '--output-format',
    'stream-json',
    '--verbose',
    '--permission-mode',
    c.permissionMode,
    // Anything that would need a human prompt is denied, not left hanging.
    '--permission-prompts',
    'none',
    '--settings',
    jsonEncode(settings),
    '--append-system-prompt',
    appended,
    '--name',
    'bridge $executionId',
    if (model != null) ...['--model', model],
    if (effort != null) ...['--effort', effort],
    if (c.maxBudgetUsd != null) ...['--max-budget-usd', '${c.maxBudgetUsd}'],
    if (resumeSessionId != null) ...['--resume', resumeSessionId],
  ];
}
