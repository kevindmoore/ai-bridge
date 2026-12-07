import 'dart:async';

class BridgeEvent {
  BridgeEvent(this.type, this.data);
  final String type;
  final Map<String, dynamic> data;
}

abstract class EventConnection {
  Stream<BridgeEvent> get events;
  void close();
}

abstract class BridgeEvents {
  EventConnection open(String path);

  /// Fires when the browser reports the network is back or the page became visible again. A stream that went
  /// half-open while suspended raises no error of its own, so this is what makes the controller re-establish it.
  Stream<void> get networkBack;
}
