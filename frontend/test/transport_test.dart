import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:bridge_monitor/data/bridge_api.dart';
import 'package:bridge_monitor/state/monitor_controller.dart';

import 'support.dart' as fixture;

class _Adapter implements HttpClientAdapter {
  _Adapter(this.respond);
  final Future<ResponseBody> Function(RequestOptions, Future<void>?) respond;
  final requests = <String>[];
  bool cancelled = false;
  @override
  Future<ResponseBody> fetch(
    RequestOptions o,
    Stream<Uint8List>? s,
    Future<void>? cancel,
  ) {
    requests.add('${o.method} ${o.path}');
    cancel?.then((_) => cancelled = true);
    return respond(o, cancel);
  }

  @override
  void close({bool force = false}) {}
}

ResponseBody _json(String body, int status) => ResponseBody.fromString(
  body,
  status,
  headers: {
    Headers.contentTypeHeader: ['application/json'],
  },
);

void main() {
  test('a mutation that never completes is cancelled on the client, reported uncertain, and sent exactly once', () async {
    final adapter = _Adapter((_, _) => Completer<ResponseBody>().future);
    final api = BridgeApi(
      Dio()..httpClientAdapter = adapter,
      mutationBound: const Duration(milliseconds: 80),
    );
    await expectLater(
      api.post('approvals/demo/controls', {'a': 1}, 'decision'),
      throwsA(
        isA<BridgeFailure>()
            .having((e) => e.uncertain, 'uncertain', true)
            .having(
              (e) => e.message,
              'message',
              contains('may have completed'),
            ),
      ),
    );
    await Future<void>.delayed(Duration.zero);
    expect(adapter.requests, hasLength(1));
    expect(
      adapter.cancelled,
      true,
      reason: 'client cancel is requested, but this does not prove the server abandoned the action',
    );
  });
  test('a transport timeout on a mutation is uncertain; on a read it is a plain delay', () async {
    final api = BridgeApi(
      Dio()
        ..httpClientAdapter = _Adapter(
          (o, _) => throw DioException.receiveTimeout(
            timeout: const Duration(seconds: 1),
            requestOptions: o,
          ),
        ),
    );
    await expectLater(
      api.post('x', {}, 'decision'),
      throwsA(
        isA<BridgeFailure>().having((e) => e.uncertain, 'uncertain', true),
      ),
    );
    await expectLater(
      api.get('overview'),
      throwsA(
        isA<BridgeFailure>()
            .having((e) => e.uncertain, 'uncertain', false)
            .having((e) => e.message, 'm', contains('did not answer in time')),
      ),
    );
  });
  test(
    'a definite server refusal stays certain and keeps its reason',
    () async {
      final api = BridgeApi(
        Dio()
          ..httpClientAdapter = _Adapter(
            (_, _) async => _json(
              '{"error":"The exact proposal changed or was already decided. Refresh before acting."}',
              409,
            ),
          ),
      );
      await expectLater(
        api.post('x', {}, 'decision'),
        throwsA(
          isA<BridgeFailure>()
              .having((e) => e.uncertain, 'uncertain', false)
              .having((e) => e.message, 'm', contains('Refresh before acting')),
        ),
      );
    },
  );
  test(
    '401 asks for sign-in without navigating away, so unsent drafts survive',
    () async {
      final adapter = _Adapter(
        (_, _) async => _json('{"error":"login_required"}', 401),
      );
      final api = BridgeApi(Dio()..httpClientAdapter = adapter);
      final c = MonitorController(api, fixture.FakeEvents());
      await expectLater(api.get('overview'), throwsA(isA<BridgeFailure>()));
      expect(c.signInRequired.peek(), true);
      expect(c.notice.peek(), contains('Nothing was discarded'));
      await c.dispose();
    },
  );
}
