import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// Subscription-only billing policy (fail closed).
///
/// Claude Code launched by the bridge must authenticate with the owner's
/// claude.ai subscription. Every variable that could make it use an API key,
/// a token for pay-as-you-go usage, or another provider is removed from the
/// child environment only (the user's own environment and stored
/// credentials are untouched), and the result is verified before launch.

/// Exact variables removed from the Claude Code and AGY child environments.
const blockedEnvVars = {
  'ANTHROPIC_API_KEY',
  'ANTHROPIC_AUTH_TOKEN',
  'ANTHROPIC_BASE_URL',
  'ANTHROPIC_CUSTOM_HEADERS',
  'ANTHROPIC_BEDROCK_BASE_URL',
  'ANTHROPIC_VERTEX_BASE_URL',
  'ANTHROPIC_VERTEX_PROJECT_ID',
  'ANTHROPIC_FOUNDRY_API_KEY',
  'ANTHROPIC_FOUNDRY_BASE_URL',
  'ANTHROPIC_FOUNDRY_RESOURCE',
  'AWS_BEARER_TOKEN_BEDROCK',
  'CLAUDE_CODE_USE_BEDROCK',
  'CLAUDE_CODE_USE_VERTEX',
  'CLAUDE_CODE_USE_FOUNDRY',
  'CLAUDE_CODE_SKIP_BEDROCK_AUTH',
  'CLAUDE_CODE_SKIP_VERTEX_AUTH',
  'CLAUDE_CODE_SKIP_FOUNDRY_AUTH',
  'CLAUDE_CODE_API_KEY_HELPER_TTL_MS',
  'GEMINI_API_KEY',
  'GOOGLE_API_KEY',
  'GOOGLE_GENERATIVE_AI_API_KEY',
  'OPENAI_API_KEY',
};

/// Any other ANTHROPIC_*, GEMINI_API_*, or provider switch is removed too (fail closed).
bool isBlockedEnvVar(String name) =>
    blockedEnvVars.contains(name) ||
    name.startsWith('ANTHROPIC_') ||
    name.startsWith('GEMINI_API_') ||
    name.startsWith('CLAUDE_CODE_USE_') ||
    (name.startsWith('CLAUDE_CODE_SKIP_') && name.endsWith('_AUTH'));

/// Result of checking `claude auth status` in the child environment.
class AuthVerification {
  AuthVerification({
    required this.ok,
    required this.reason,
    this.method,
    this.subscription,
    this.apiKeySource,
    this.provider,
    DateTime? at,
  }) : at = at ?? DateTime.now().toUtc();

  final bool ok;
  final String reason;
  final String? method, subscription, apiKeySource, provider;
  final DateTime at;

  Map<String, Object?> toJson() => {
    'ok': ok,
    'reason': reason,
    'method': method,
    'subscription': subscription,
    'api_key_source': apiKeySource,
    'provider': provider,
    'verified_at': at.toIso8601String(),
  };

  /// Accepts only: logged in via claude.ai, first-party provider, no API
  /// key source of any kind, and a named subscription plan.
  static AuthVerification fromStatus(Map<String, Object?> s) {
    AuthVerification no(String why) => AuthVerification(
      ok: false,
      reason: why,
      method: s['authMethod'] as String?,
      subscription: s['subscriptionType'] as String?,
      apiKeySource: s['apiKeySource'] as String?,
      provider: s['apiProvider'] as String?,
    );
    if (s['loggedIn'] != true) return no('Claude Code is not logged in.');
    if (s['apiKeySource'] != null && s['apiKeySource'] != 'none') {
      return no(
        'Claude Code would authenticate with an API key '
        '(${s['apiKeySource']}), which is billed separately.',
      );
    }
    if (s['authMethod'] != 'claude.ai') {
      return no(
        'Claude Code is not using a claude.ai subscription login '
        '(auth method: ${s['authMethod'] ?? 'unknown'}).',
      );
    }
    if (s['apiProvider'] != 'firstParty') {
      return no(
        'Claude Code is configured for another provider '
        '(${s['apiProvider']}).',
      );
    }
    final plan = s['subscriptionType'];
    if (plan is! String || plan.isEmpty) {
      return no('The claude.ai login does not report a subscription plan.');
    }
    return AuthVerification(
      ok: true,
      reason: 'claude.ai subscription ($plan), no API key in use',
      method: 'claude.ai',
      subscription: plan,
      provider: 'firstParty',
    );
  }
}

/// Runs `claude auth status --json` with exactly the environment the task
/// would get. Any failure, timeout or unexpected output refuses the launch.
Future<AuthVerification> verifySubscription({
  required String executable,
  required Map<String, String> environment,
  required String workingDirectory,
}) async {
  try {
    final p = await Process.start(
      executable,
      ['auth', 'status', '--json'],
      environment: environment,
      includeParentEnvironment: false,
      workingDirectory: workingDirectory,
    );
    final out = p.stdout.transform(utf8.decoder).join();
    unawaited(p.stderr.drain<void>());
    final code = await p.exitCode.timeout(
      const Duration(seconds: 30),
      onTimeout: () {
        p.kill(ProcessSignal.sigkill);
        return -1;
      },
    );
    final text = await out;
    final start = text.indexOf('{');
    if (start < 0) {
      return AuthVerification(
        ok: false,
        reason:
            '`claude auth status --json` returned no status (exit code $code).',
      );
    }
    final decoded = jsonDecode(text.substring(start));
    if (decoded is! Map) throw const FormatException('not an object');
    final v = AuthVerification.fromStatus(Map<String, Object?>.from(decoded));
    if (code != 0 && v.ok) {
      return AuthVerification(
        ok: false,
        reason: '`claude auth status` exited with $code.',
      );
    }
    return v;
  } catch (e) {
    return AuthVerification(
      ok: false,
      reason: 'Could not verify Claude Code authentication: $e',
    );
  }
}

/// Runtime check of the `apiKeySource` in Claude Code's init event.
bool initApiKeySourceAllowed(Object? source) =>
    source == null || source == 'none';
