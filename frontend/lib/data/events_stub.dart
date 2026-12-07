import 'events.dart';

class BrowserEvents implements BridgeEvents {
  @override
  EventConnection open(String path) =>
      throw UnsupportedError('Browser event source');
  @override
  Stream<void> get networkBack => const Stream.empty();
}
