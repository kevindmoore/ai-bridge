import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Largest complete webhook body ChatGPT accepts (MCP Events).
const maxWebhookBody = 256 * 1024;

/// One bounded request (not a workflow limit): the attempt ends, the
/// outbox retries.
const webhookRequestTimeout = Duration(seconds: 10);

/// The result of one webhook POST.
typedef WebhookResponse = ({int? status, String body, String? error});

/// Sends one signed POST; tests substitute a fake.
typedef WebhookSend =
    Future<WebhookResponse> Function(
      Uri url,
      Map<String, String> headers,
      List<int> body,
    );

/// Resolves a host to addresses; tests substitute a fake.
typedef AddressLookup = Future<List<InternetAddress>> Function(String host);

/// A Standard Webhooks signing secret: `whsec_` plus base64 of 24–64 bytes.
List<int>? webhookKey(String secret) {
  if (!secret.startsWith('whsec_')) return null;
  try {
    final key = base64.decode(secret.substring(6));
    return key.length >= 24 && key.length <= 64 ? key : null;
  } on FormatException {
    return null;
  }
}

/// Standard Webhooks `webhook-signature`: `v1,` + base64 HMAC-SHA256 over
/// `{id}.{timestamp}.{body}`. With a rotated secret, both signatures are
/// sent, space-separated.
String webhookSignature(
  List<List<int>> keys,
  String id,
  int timestamp,
  List<int> body,
) => [
  for (final key in keys)
    'v1,${base64.encode(Hmac(sha256, key).convert([...utf8.encode('$id.$timestamp.'), ...body]).bytes)}',
].join(' ');

/// Why [url] may not receive a callback, or null. HTTPS only, no
/// credentials or fragment.
String? callbackUrlProblem(Uri url) {
  if (url.scheme != 'https') return 'callback must use https';
  if (url.host.isEmpty) return 'callback has no host';
  if (url.userInfo.isNotEmpty) return 'callback must not carry credentials';
  if (url.hasFragment) return 'callback must not have a fragment';
  return null;
}

/// Whether [a] is a public unicast address (not loopback, private,
/// link-local, shared, multicast, documentation, reserved or unspecified).
bool isPublicAddress(InternetAddress a) {
  final b = a.rawAddress;
  if (a.type == InternetAddressType.IPv4) {
    final x = b[0], y = b[1];
    return !(x == 0 ||
        x == 10 ||
        x == 127 ||
        (x == 100 && y >= 64 && y <= 127) ||
        (x == 169 && y == 254) ||
        (x == 172 && y >= 16 && y <= 31) ||
        (x == 192 && y == 0 && (b[2] == 0 || b[2] == 2)) ||
        (x == 192 && y == 168) ||
        (x == 198 && (y == 18 || y == 19)) ||
        (x == 198 && y == 51 && b[2] == 100) ||
        (x == 203 && y == 0 && b[2] == 113) ||
        x >= 224);
  }
  if (b.length != 16) return false;
  // IPv4-mapped (::ffff:a.b.c.d): judged as IPv4.
  if (b.sublist(0, 10).every((v) => v == 0) && b[10] == 0xff && b[11] == 0xff) {
    return isPublicAddress(InternetAddress.fromRawAddress(b.sublist(12)));
  }
  final first = b[0];
  return !(b.every((v) => v == 0) || // ::
      (b.sublist(0, 15).every((v) => v == 0) && b[15] == 1) || // ::1
      (first & 0xfe) == 0xfc || // fc00::/7 unique local
      (first == 0xfe && (b[1] & 0xc0) == 0x80) || // fe80::/10
      first == 0xff || // multicast
      (first == 0x20 && b[1] == 0x01 && b[2] == 0x0d && b[3] == 0xb8)); // doc
}

/// The real sender: resolves the host, refuses any non-public address,
/// connects to the validated address while verifying TLS for the original
/// hostname, and never follows redirects.
Future<WebhookResponse> sendWebhook(
  Uri url,
  Map<String, String> headers,
  List<int> body, {
  AddressLookup lookup = InternetAddress.lookup,
}) async {
  final problem = callbackUrlProblem(url);
  if (problem != null) return (status: null, body: '', error: problem);
  final List<InternetAddress> addresses;
  try {
    addresses = await lookup(url.host).timeout(webhookRequestTimeout);
  } catch (e) {
    return (status: null, body: '', error: 'dns: $e');
  }
  if (addresses.isEmpty || !addresses.every(isPublicAddress)) {
    return (
      status: null,
      body: '',
      error: 'callback resolves to a non-public address',
    );
  }
  final target = addresses.first;
  final port = url.hasPort ? url.port : 443;
  final client = HttpClient()
    ..connectionTimeout = webhookRequestTimeout
    ..connectionFactory = (uri, proxyHost, proxyPort) async {
      final socket = Socket.connect(
        target,
        port,
        timeout: webhookRequestTimeout,
      ).then((s) => SecureSocket.secure(s, host: url.host));
      return ConnectionTask.fromSocket(socket, () {});
    };
  try {
    final req = await client.postUrl(url).timeout(webhookRequestTimeout);
    req.followRedirects = false;
    headers.forEach(req.headers.set);
    req.contentLength = body.length;
    req.add(body);
    final res = await req.close().timeout(webhookRequestTimeout);
    final text = await res
        .transform(utf8.decoder)
        .join()
        .timeout(webhookRequestTimeout);
    return (
      status: res.statusCode,
      body: text.length > 4096 ? text.substring(0, 4096) : text,
      error: res.isRedirect || (res.statusCode >= 300 && res.statusCode < 400)
          ? 'redirects are not followed'
          : null,
    );
  } catch (e) {
    return (status: null, body: '', error: 'network: ${e.runtimeType}');
  } finally {
    client.close(force: true);
  }
}
