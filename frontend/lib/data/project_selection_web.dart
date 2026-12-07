import 'package:web/web.dart' as web;

const _key = 'bridge.monitor.project';
String? savedProject() {
  try {
    return web.window.localStorage.getItem(_key);
  } catch (_) {
    return null;
  }
}

/// Diagnostic only: a shorter mutation bound (milliseconds) for isolated tests. Unset in normal use.
Duration? requestBoundOverride() {
  try {
    final v = int.tryParse(
      web.window.localStorage.getItem('bridge.monitor.requestBoundMs') ?? '',
    );
    return v == null || v < 200 ? null : Duration(milliseconds: v);
  } catch (_) {
    return null;
  }
}

void saveProject(String id) {
  try {
    web.window.localStorage.setItem(_key, id);
  } catch (_) {
    /* Storage restrictions must not prevent monitoring. */
  }
}
