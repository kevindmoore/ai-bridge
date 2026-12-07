/// How MCP requests have fared against OAuth since the bridge started.
/// Records outcomes and client names only; never token values.
class McpAuthStats {
  DateTime? lastAuthenticatedAt;
  String? lastAuthenticatedClient;
  int authenticated = 0;
  DateTime? lastProbeAt;
  int probes = 0;
  DateTime? lastRejectedAt;
  String? lastRejectedReason;
  final Map<String, int> rejected = {};
  int rejectedSinceSuccess = 0;

  /// [reason]: missing_token (ChatGPT's normal unauthenticated discovery
  /// request), expired_token or unknown_token (revoked, from an earlier
  /// bridge state, or never issued).
  void recordRejected(String reason) {
    final now = DateTime.now().toUtc();
    if (reason == 'missing_token') {
      lastProbeAt = now;
      probes++;
      return;
    }
    lastRejectedAt = now;
    lastRejectedReason = reason;
    rejected[reason] = (rejected[reason] ?? 0) + 1;
    rejectedSinceSuccess++;
  }

  void recordAuthenticated(String client) {
    lastAuthenticatedAt = DateTime.now().toUtc();
    lastAuthenticatedClient = client;
    authenticated++;
    rejectedSinceSuccess = 0;
  }

  Map<String, Object?> toJson() => {
    'last_authenticated_at': lastAuthenticatedAt?.toIso8601String(),
    'last_authenticated_client': lastAuthenticatedClient,
    'authenticated_requests': authenticated,
    'last_unauthenticated_probe_at': lastProbeAt?.toIso8601String(),
    'unauthenticated_probes': probes,
    'last_rejected_at': lastRejectedAt?.toIso8601String(),
    'last_rejected_reason': lastRejectedReason,
    'rejected': rejected,
    'rejected_since_last_success': rejectedSinceSuccess,
  };
}
