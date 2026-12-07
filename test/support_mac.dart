import 'support_chrome.dart';

export 'support_chrome.dart';

/// The Mac's session (lock, display sleep, screen saver) around the fake
/// Chrome. The "cloud" in these tests is the bridge's own MCP tools called
/// with source="scheduled_task", exactly as a ChatGPT scheduled task would
/// call them; whether ChatGPT really can is not something a test can show.
class FakeMac extends FakeChrome {
  FakeMac([super.windows]);

  bool locked = false;
  bool asleep = false;
  bool saver = false;

  bool get chrome => running;
  set chrome(bool v) => running = v;

  /// The messages submitted (to the Bridge window only).
  List<String> get submitted => [for (final s in submits) s.$2];

  bool get _available => !locked && !asleep && !saver;

  @override
  Future<Map<String, Object?>> helper(
    List<String> args, [
    Map<String, String>? env,
  ]) async {
    if (args.first == 'env') {
      return {
        'all_displays_asleep': asleep,
        'screen_locked': locked || asleep || saver,
        'screensaver': saver,
      };
    }
    if (!_available && (args.first == 'inspect' || args.first == 'submit')) {
      return {
        'ok': false,
        'submitted': false,
        'error': 'No visible Chrome tab shows exactly ${args[1]}.',
      };
    }
    return super.helper(args, env);
  }
}
