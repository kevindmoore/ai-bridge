import 'dart:io';

/// Headers a forwarding proxy or tunnel adds. cloudflared sends Cf-Ray,
/// Cf-Connecting-Ip, Cdn-Loop and X-Forwarded-*; a direct request from a
/// browser on this Mac sends none of them.
const _proxyHeaders = [
  'cf-ray',
  'cf-connecting-ip',
  'cf-ipcountry',
  'cf-visitor',
  'cdn-loop',
  'x-forwarded-for',
  'x-forwarded-host',
  'x-forwarded-proto',
  'forwarded',
  'x-real-ip',
  'true-client-ip',
];

/// True only for a request made directly to the loopback listener with a
/// loopback Host header. Tunnel traffic (which carries the public hostname
/// and proxy headers) and DNS-rebinding attempts (foreign Host) fail.
bool isDirectLocalRequest(HttpRequest req, int port) {
  final remote = req.connectionInfo?.remoteAddress;
  if (remote == null || !remote.isLoopback) return false;
  for (final h in _proxyHeaders) {
    if (req.headers.value(h) != null) return false;
  }
  final host = req.headers.value(HttpHeaders.hostHeader);
  return host != null && localOrigins(port).contains('http://$host');
}

Set<String> localOrigins(int port) => {
  'http://127.0.0.1:$port',
  'http://localhost:$port',
  'http://[::1]:$port',
};

/// Rejects cross-site browser requests: other websites cannot read the
/// dashboard APIs even if they guess a URL (the cookie is SameSite=Strict,
/// and this check covers browsers that send Origin / Sec-Fetch-Site).
bool isSameOrigin(HttpRequest req, Set<String> origins) {
  final site = req.headers.value('sec-fetch-site');
  if (site != null && site != 'same-origin' && site != 'none') return false;
  final origin = req.headers.value('origin');
  return origin == null || origins.contains(origin);
}
