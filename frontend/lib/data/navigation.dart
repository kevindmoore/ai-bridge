import 'navigation_stub.dart'
    if (dart.library.js_interop) 'navigation_web.dart'
    as platform;

void openBrowserLink(String value, {bool sameTab = false}) {
  final uri = Uri.tryParse(value);
  if (uri == null) return;
  if (sameTab) {
    if (uri.hasAuthority || !uri.path.startsWith('/monitor')) return;
  } else if (!['http', 'https'].contains(uri.scheme) &&
      !(uri.scheme.isEmpty && !uri.hasAuthority && uri.path.startsWith('/'))) {
    return;
  }
  platform.openLink(value, sameTab: sameTab);
}
