import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import 'events.dart';

class BrowserEvents implements BridgeEvents {
  @override
  EventConnection open(String path) => _Connection(path);

  @override
  Stream<void> get networkBack {
    late StreamController<void> out;
    late JSFunction online, visible;
    out = StreamController<void>.broadcast(
      onListen: () {
        online = ((web.Event _) => out.add(null)).toJS;
        visible = ((web.Event _) {
          if (web.document.visibilityState == 'visible') out.add(null);
        }).toJS;
        web.window.addEventListener('online', online);
        web.document.addEventListener('visibilitychange', visible);
      },
      onCancel: () {
        web.window.removeEventListener('online', online);
        web.document.removeEventListener('visibilitychange', visible);
      },
    );
    return out.stream;
  }
}

class _Connection implements EventConnection {
  _Connection(String path)
    : source = web.EventSource(
        '/monitor/api/$path',
        web.EventSourceInit(withCredentials: true),
      ) {
    for (final type in [
      'overview',
      'completion',
      'summary',
      'log',
      'gap',
      'reset',
      'open',
      'error',
      'session_expired',
      'heartbeat',
    ]) {
      source.addEventListener(
        type,
        ((web.Event e) {
          if (controller.isClosed) return;
          if (type == 'open' || type == 'error' || type == 'session_expired') {
            controller.add(BridgeEvent(type, {}));
            return;
          }
          try {
            final data = jsonDecode(
              (e as web.MessageEvent).data.dartify() as String,
            );
            if (data is Map) {
              controller.add(
                BridgeEvent(type, Map<String, dynamic>.from(data)),
              );
            }
          } catch (_) {
            controller.add(BridgeEvent('invalid', {}));
          }
        }).toJS,
      );
    }
  }
  final web.EventSource source;
  final controller = StreamController<BridgeEvent>.broadcast();
  @override
  Stream<BridgeEvent> get events => controller.stream;
  @override
  void close() {
    source.close();
    unawaited(controller.close());
  }
}
