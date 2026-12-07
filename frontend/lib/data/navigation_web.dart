import 'package:web/web.dart' as web;

void openLink(String value, {bool sameTab = false}) {
  if (sameTab) {
    web.window.location.href = value;
  } else {
    web.window.open(value, '_blank', 'noopener,noreferrer');
  }
}
