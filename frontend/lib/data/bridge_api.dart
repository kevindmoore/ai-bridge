import 'dart:async';

import 'package:dio/dio.dart';

import 'models.dart';

/// What happened to an owner action that did not end in a confirmed save.
enum Submission {
  /// Nothing reached the Bridge as a write.
  notSubmitted,

  /// The Bridge answered and recorded nothing.
  notSaved,

  /// The write may have been saved; the saved state is still being checked.
  unknown,
}

class BridgeFailure implements Exception {
  BridgeFailure(
    this.message, {
    this.uncertain = false,
    this.details = '',
    this.retryable = false,
    Submission? submission,
  }) : submission =
           submission ?? (uncertain ? Submission.unknown : Submission.notSaved);

  /// Plain words for the owner; never a bare internal code.
  final String message;
  final bool uncertain;

  /// Technical facts (HTTP status, error code), shown only on request.
  final String details;

  /// Repeating the same request later may succeed (a temporary refusal).
  final bool retryable;
  final Submission submission;
  @override
  String toString() => message;
}

/// Plain words for the Bridge's machine-readable refusals. A message that is
/// already a sentence is shown as written.
String bridgeRefusal(String code, int? status) => switch (code) {
  'identity_unverified' => 'The Bridge could not confirm, just now, that this browser belongs to your Mac account, so it refused the request for safety. This is usually temporary while the Bridge is busy. Try again in a moment.',
  'other_user' => 'The Bridge refused this browser because it belongs to a different account on this Mac. Open the Monitor from the Mac account that runs the Bridge.',
  'not_found' => 'The Bridge did not recognize this request.',
  _ when RegExp(r'^[a-z][a-z0-9_]*$').hasMatch(code) =>
    'The Bridge refused this request${status == null ? '' : ' (HTTP $status)'}.',
  _ => code,
};

class BridgeApi {
  /// Per-request bounds only: one call cannot hang forever. A bound ending is
  /// never a workflow decision. A mutation that hits its bound is reported as
  /// uncertain (the server may have completed it) and is never resent. The
  /// browser's XHR timeout is connectTimeout+receiveTimeout; aborting the
  /// request on the client does not prove the server abandoned the action.
  BridgeApi(
    this.dio, {
    this.onSignInRequired,
    this.readBound = const Duration(seconds: 30),
    this.mutationBound = const Duration(seconds: 90),
  });
  final Dio dio;
  void Function()? onSignInRequired;
  final Duration readBound, mutationBound;

  /// Outer guard slightly above the transport bound, for an adapter that never completes.
  Duration get mutationGuard {
    final slack = mutationBound ~/ 4;
    return mutationBound +
        (slack < const Duration(seconds: 20)
            ? slack
            : const Duration(seconds: 20));
  }

  static const uncertainMessage =
      'The Bridge did not confirm this action. The server may have completed it. Nothing was resent; the current saved state is being re-read. Check it before repeating the action.';
  BridgeFailure failure(DioException e, {bool mutation = false}) {
    final code = text(object(e.response?.data)['error']);
    final status = e.response?.statusCode;
    final details = [
      if (status != null) 'HTTP $status',
      if (code.isNotEmpty) 'error: $code',
      if (status == null) 'transport: ${e.type.name}',
    ].join(', ');
    final retryable =
        status == 503 || object(e.response?.data)['retryable'] == true;
    if (e.response?.statusCode == 401) onSignInRequired?.call();
    final transport =
        e.response == null &&
        const [
          DioExceptionType.connectionTimeout,
          DioExceptionType.receiveTimeout,
          DioExceptionType.sendTimeout,
          DioExceptionType.cancel,
          DioExceptionType.connectionError,
        ].contains(e.type);
    if (mutation && transport) {
      return BridgeFailure(uncertainMessage, uncertain: true, details: details);
    }
    if (!mutation && transport && e.type != DioExceptionType.cancel) {
      return BridgeFailure(
        'The Bridge did not answer in time. Showing the last recorded state; it will be re-read when the connection recovers.',
        details: details,
        retryable: true,
      );
    }
    return BridgeFailure(
      details: details,
      retryable: retryable,
      code == 'owner_authentication_required'
          ? 'This session is not verified as an owner. Sign in again before approving.'
          : code == 'operation_unavailable_remotely'
          ? text(
              object(e.response?.data)['reason'],
              'This operation is intentionally unavailable remotely.',
            )
          : code == 'https_required'
          ? 'Open the HTTPS Monitor address before signing in.'
          : code == 'login_required'
          ? 'Your remote session requires sign-in.'
          : code == 'read_only'
          ? 'This operation requires the local owner on the Mac.'
          : code.isNotEmpty
          ? bridgeRefusal(code, status)
          : mutation
          ? 'The result could not be confirmed. Refresh before retrying; this action is not resent automatically.'
          : e.message ?? 'The Bridge did not answer.',
      uncertain: mutation && e.response == null,
    );
  }

  Future<void> logout() async {
    await dio.post<dynamic>('/monitor/logout');
  }

  /// [onStamp] is called, before the body is returned, with when/by which server process/at which state revision
  /// the response was built (absent from an older server). Called synchronously, so the stamp always belongs to the
  /// response it accompanies even when reads overlap.
  Future<Json> get(String path, {void Function(Stamp)? onStamp}) async {
    try {
      final response = await dio.get<dynamic>(
        '/monitor/api/$path',
        options: Options(receiveTimeout: readBound),
      );
      final h = response.headers;
      final at = DateTime.tryParse(h.value('x-bridge-generated-at') ?? '');
      final boot = h.value('x-bridge-boot-id');
      if (onStamp != null && (at != null || boot != null)) {
        onStamp(Stamp(at, boot, int.tryParse(h.value('x-bridge-revision') ?? '')));
      }
      return object(response.data);
    } on DioException catch (e) {
      throw failure(e);
    }
  }

  Future<Json> post(String path, Json body, String action) async {
    final token = CancelToken();
    try {
      final response = await dio
          .post<dynamic>(
            '/monitor/api/$path',
            data: body,
            cancelToken: token,
            options: Options(
              headers: {'X-Bridge-Monitor-Action': action},
              receiveTimeout: mutationBound,
            ),
          )
          .timeout(
            mutationGuard,
            onTimeout: () {
              token.cancel('The request bound ended.');
              throw TimeoutException('mutation guard');
            },
          );
      return object(response.data);
    } on DioException catch (e) {
      throw failure(e, mutation: true);
    } on TimeoutException {
      throw BridgeFailure(
        uncertainMessage,
        uncertain: true,
        details: 'no answer within ${mutationGuard.inSeconds} s',
      );
    }
  }
}


/// When, by which server process and at which state revision a response was built.
class Stamp {
  const Stamp(this.at, this.boot, this.revision);
  final DateTime? at;
  final String? boot;
  final int? revision;
}
