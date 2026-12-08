import 'dart:convert';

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

// The HTML Monitor's keys: both Monitors share the page origin, so a notice dismissed in one is dismissed in both.
const _dismissedKey = 'monitor.dismissedNotices';
const _dismissedCompletionsKey = 'monitor.dismissedCompletions';

/// Notification ids the owner dismissed in this browser.
Set<String> dismissedNotices() {
  try {
    final raw = web.window.localStorage.getItem(_dismissedKey);
    final list = raw == null ? const <dynamic>[] : jsonDecode(raw);
    return list is List ? list.whereType<String>().toSet() : <String>{};
  } catch (_) {
    return <String>{};
  }
}

void _appendBounded(String key, String item) {
  final raw = web.window.localStorage.getItem(key);
  final parsed = raw == null ? const <dynamic>[] : jsonDecode(raw);
  final list = [
    ...(parsed is List ? parsed.whereType<String>() : const <String>[]).where((e) => e != item),
    item,
  ];
  // Bounded like the HTML Monitor's list: the newest 300.
  final kept = list.length > 300 ? list.sublist(list.length - 300) : list;
  web.window.localStorage.setItem(key, jsonEncode(kept));
}

void dismissNotice(String id) {
  try {
    _appendBounded(_dismissedKey, id);
    if (id.startsWith('review:')) _appendBounded(_dismissedCompletionsKey, id.substring(7));
  } catch (_) {
    /* Storage restrictions must not prevent monitoring. */
  }
}

void clearDismissedNotices() {
  try {
    web.window.localStorage.removeItem(_dismissedKey);
    web.window.localStorage.removeItem(_dismissedCompletionsKey);
  } catch (_) {
    /* Storage restrictions must not prevent monitoring. */
  }
}

void saveProject(String id) {
  try {
    web.window.localStorage.setItem(_key, id);
  } catch (_) {
    /* Storage restrictions must not prevent monitoring. */
  }
}
