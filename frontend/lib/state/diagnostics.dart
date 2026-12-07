import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:signals_flutter/signals_flutter.dart';

/// One distinct display or data problem. Repeats of the same signature increment
/// [count] instead of adding rows, so a rebuild loop cannot grow this without bound.
class DiagnosticRecord {
  DiagnosticRecord(
    this.reference,
    this.kind,
    this.summary,
    this.detail,
    this.firstAt,
  ) : lastAt = firstAt;
  final String reference, kind, summary, detail;
  final DateTime firstAt;
  DateTime lastAt;
  int count = 1;
}

/// Technical diagnostics for display failures. Owner-facing text carries only the
/// reference; the exception type, a trimmed message and the top stack frames are
/// readable under Details -> Diagnostics. Nothing is sent anywhere automatically.
class DisplayDiagnostics {
  DisplayDiagnostics._();
  static final instance = DisplayDiagnostics._();
  final records = signal<List<DiagnosticRecord>>([]);
  final _byReference = <String, DiagnosticRecord>{};

  /// Stable for the same kind, exception type and first message line.
  static String referenceFor(String kind, Object? error) {
    final line = _firstLine('$error');
    final basis = '$kind|${error.runtimeType}|$line';
    var h = 0x811c9dc5;
    for (final unit in basis.codeUnits) {
      h ^= unit;
      h = (h * 0x01000193) & 0xffffffff;
    }
    return 'DIAG-${h.toRadixString(16).padLeft(8, '0').toUpperCase()}';
  }

  static String _firstLine(String s) {
    final line = s.split('\n').first.trim();
    return line.length > 300 ? '${line.substring(0, 300)}…' : line;
  }

  String report(
    String kind,
    String summary, {
    Object? error,
    StackTrace? stack,
    DateTime? now,
  }) {
    final ref = referenceFor(kind, error ?? summary);
    final at = now ?? DateTime.now();
    final existing = _byReference[ref];
    if (existing != null) {
      existing.count++;
      existing.lastAt = at;
      records.value = [...records.peek()];
      return ref;
    }
    final frames = (stack?.toString().split('\n') ?? const <String>[])
        .where((l) => l.trim().isNotEmpty)
        .take(8)
        .join('\n');
    final detail = [
      if (error != null) '${error.runtimeType}: ${_firstLine('$error')}',
      if (frames.isNotEmpty) frames,
    ].join('\n');
    final record = DiagnosticRecord(ref, kind, summary, detail, at);
    _byReference[ref] = record;
    records.value = [...records.peek(), record];
    // The browser console is the existing logging path for a release web build.
    debugPrint('[bridge-monitor-diagnostic] $ref $kind: $summary');
    return ref;
  }

  @visibleForTesting
  void clear() {
    _byReference.clear();
    records.value = [];
  }
}

/// Keeps Flutter's normal error reporting and records a diagnostic for each error.
/// Returns a function that restores the previous handlers (used by tests).
VoidCallback installDisplayDiagnostics() {
  final previousFlutter = FlutterError.onError,
      previousPlatform = PlatformDispatcher.instance.onError,
      previousBuilder = ErrorWidget.builder;
  FlutterError.onError = (details) {
    DisplayDiagnostics.instance.report(
      'widget',
      'A section of the page failed to display.',
      error: details.exception,
      stack: details.stack,
    );
    if (previousFlutter != null) {
      previousFlutter(details);
    } else {
      FlutterError.presentError(details);
    }
  };
  PlatformDispatcher.instance.onError = (error, stack) {
    DisplayDiagnostics.instance.report(
      'async',
      'An unexpected background error occurred.',
      error: error,
      stack: stack,
    );
    return previousPlatform?.call(error, stack) ?? false;
  };
  ErrorWidget.builder = (details) => DisplayFailure(
    reference: DisplayDiagnostics.referenceFor('widget', details.exception),
  );
  return () {
    FlutterError.onError = previousFlutter;
    PlatformDispatcher.instance.onError = previousPlatform;
    ErrorWidget.builder = previousBuilder;
  };
}

/// Self-contained so it can render even when the failure is above any Theme or Directionality.
class DisplayFailure extends StatelessWidget {
  const DisplayFailure({super.key, required this.reference});
  final String reference;
  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: TextDirection.ltr,
    child: Semantics(
      container: true,
      label: 'This section could not be displayed. Reference $reference.',
      child: Container(
        key: const Key('display-failure'),
        width: double.infinity,
        margin: const EdgeInsets.symmetric(vertical: 8),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          border: Border.all(color: const Color(0xff8a6d3b)),
          color: const Color(0xff2a2418),
        ),
        child: DefaultTextStyle(
          style: const TextStyle(
            color: Color(0xffe8dcc0),
            fontSize: 14,
            height: 1.5,
          ),
          child: Text(
            'This section could not be displayed. The rest of the Monitor and your saved work are unaffected. Reference $reference; technical detail is under Details → Diagnostics.',
          ),
        ),
      ),
    ),
  );
}
