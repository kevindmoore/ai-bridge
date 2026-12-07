import 'dart:io';

/// Cross-process exclusion for state files: an OS advisory lock (fcntl) on
/// [path]. The kernel releases it when the holding process exits, so a
/// crash never leaves it held and no elapsed-time "stale lock" rule is
/// needed. Locks exclude other processes only; inside one process, callers
/// must not interleave (synchronous bodies, or an in-process guard).
class StateLock {
  StateLock._(this._raf);
  final RandomAccessFile _raf;

  /// The lock, or null while another process holds it.
  static StateLock? tryAcquire(String path) {
    final raf = _open(path);
    try {
      raf.lockSync(FileLock.exclusive);
      return StateLock._(raf);
    } on FileSystemException {
      raf.closeSync();
      return null;
    }
  }

  /// Runs [body] holding the lock, waiting for another process to finish
  /// its (short, synchronous) change first.
  static T run<T>(String path, T Function() body) {
    final raf = _open(path);
    try {
      raf.lockSync(FileLock.blockingExclusive);
      return body();
    } finally {
      raf.closeSync(); // Closing releases the lock.
    }
  }

  void release() => _raf.closeSync();

  static RandomAccessFile _open(String path) {
    final f = File(path)..parent.createSync(recursive: true);
    return f.openSync(mode: FileMode.append);
  }
}
