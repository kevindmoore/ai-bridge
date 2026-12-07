/// Monitor views (overview, owner controls, project automation, execution
/// summaries) built once per state revision and shared by every request and
/// open page. A view is rebuilt only after a change was observed (the revision
/// moved), never on a schedule: an idle Bridge with pages open does no work.
class ViewCache {
  ViewCache(this.revision);

  /// The current state revision; every observed change increments it.
  final int Function() revision;

  final _entries = <String, ({int revision, Future<Object?> value})>{};

  /// How many views were built (diagnostics and tests: a quiet Bridge builds
  /// none).
  int builds = 0;

  /// [key]'s view at the current revision, built by [build] at most once per
  /// revision (concurrent readers share one build). A failed build is not kept.
  Future<T> get<T>(String key, Future<T> Function() build) {
    final at = revision();
    final hit = _entries[key];
    if (hit != null && hit.revision == at) return hit.value.then((v) => v as T);
    if (_entries.length > 256) {
      _entries.removeWhere((_, v) => v.revision != at);
    }
    builds++;
    final value = build();
    _entries[key] = (revision: at, value: value);
    value.then<void>(
      (_) {},
      onError: (Object _) {
        if (identical(_entries[key]?.value, value)) _entries.remove(key);
      },
    );
    return value;
  }

  /// The synchronous form of [get] for views built without awaiting.
  T sync<T>(String key, T Function() build) {
    final at = revision();
    final hit = _sync[key];
    if (hit != null && hit.revision == at) return hit.value as T;
    if (_sync.length > 256) _sync.removeWhere((_, v) => v.revision != at);
    builds++;
    final value = build();
    _sync[key] = (revision: at, value: value);
    return value;
  }

  final _sync = <String, ({int revision, Object? value})>{};
}
