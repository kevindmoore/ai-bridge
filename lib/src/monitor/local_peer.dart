import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// What the Bridge could establish about the macOS account behind a loopback
/// connection. Only [same] is ever admitted; [unverifiable] is denied too, but
/// as a temporary, retryable failure rather than as another account.
enum PeerIdentity {
  /// A process of this macOS account holds the client end of the connection.
  same,

  /// A process of another account (or root) positively holds the client end.
  different,

  /// The lookup failed, timed out, or did not find the client end (the
  /// connection may have closed meanwhile): nothing is known, nothing is
  /// admitted.
  unverifiable,
}

/// The owner of the client end of a loopback connection: the client process's
/// uid as `lsof` (and, failing that, the kernel's connection table) reports
/// it. A null [uid] with [conclusive] false means the lookup itself did not
/// complete; null with [conclusive] true means it completed and found no
/// process holding the client end.
typedef PeerOwner = ({int? uid, bool conclusive});

/// Identifies the macOS account of a local Monitor client.
///
/// One check per TCP connection: the answer is kept on that connection only
/// (see [TrackedConnections]) and dropped when it closes, so a client port
/// reused by a later connection is always checked again. Concurrent requests
/// on one connection share a single lookup. An unverifiable answer is never
/// kept: the next request looks again.
class LocalPeer {
  LocalPeer({
    Future<int?> Function(InternetAddress address, int clientPort)? ownerOf,
    Future<PeerOwner> Function(InternetAddress address, int clientPort)? lookup,
    int? uid,
    this.connections,
    this.retryDelay = const Duration(milliseconds: 150),
  }) : _lookup =
           lookup ??
           (ownerOf == null
               ? systemOwner
               : (a, p) async => (uid: await ownerOf(a, p), conclusive: true)),
       _uid = uid ?? _myUid();

  final Future<PeerOwner> Function(InternetAddress address, int clientPort)
  _lookup;
  final int _uid;

  /// The live connections of the listener that served the request, or null
  /// (no per-connection reuse: every request is checked).
  final TrackedConnections? connections;

  /// Pause before the single retry of an inconclusive lookup.
  final Duration retryDelay;

  static int _myUid() =>
      int.parse('${Process.runSync('/usr/bin/id', ['-u']).stdout}'.trim());

  Future<bool> sameUser(HttpRequest req) async =>
      await identify(req) == PeerIdentity.same;

  Future<PeerIdentity> identify(HttpRequest req) {
    final ci = req.connectionInfo;
    if (ci == null || !ci.remoteAddress.isLoopback) {
      return Future.value(PeerIdentity.unverifiable);
    }
    final connection = connections?.of(req);
    if (connection == null) return _check(ci.remoteAddress, ci.remotePort);
    // The connection this request arrived on has closed: whoever uses its
    // client port now is a different connection, so nothing is known.
    if (connection.closed) return Future.value(PeerIdentity.unverifiable);
    return connection._identity ??= _check(ci.remoteAddress, ci.remotePort)
        .then((r) {
          // Only a positive answer belongs to the connection; an unknown
          // one is asked again by the next request.
          if (r == PeerIdentity.unverifiable && !connection.closed) {
            connection._identity = null;
          }
          return r;
        });
  }

  Future<PeerIdentity> _check(InternetAddress address, int port) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      if (attempt > 0) await Future<void>.delayed(retryDelay);
      final PeerOwner owner;
      try {
        owner = await _lookup(address, port);
      } catch (_) {
        continue;
      }
      if (owner.uid != null) {
        return owner.uid == _uid ? PeerIdentity.same : PeerIdentity.different;
      }
    }
    return PeerIdentity.unverifiable;
  }

  /// How long one process inspection may take before it counts as
  /// inconclusive (and is killed).
  static const lookupBound = Duration(seconds: 4);

  /// The client-end owner from `lsof` (processes of this account), else, for a
  /// connection `lsof` could not attribute, the kernel's connection table
  /// (`netstat -anv`, which names the owning process of every account) plus
  /// that process's uid. Each step is bounded; any failure is inconclusive.
  static Future<PeerOwner> systemOwner(
    InternetAddress address,
    int clientPort,
  ) async {
    final mine = await lsofOwner(address, clientPort);
    if (mine.uid != null || !mine.conclusive) return mine;
    return netstatOwner(address, clientPort);
  }

  /// The uid owning the client end of a loopback TCP connection among the
  /// processes `lsof` can inspect (this account's).
  static Future<PeerOwner> lsofOwner(
    InternetAddress address,
    int clientPort,
  ) async {
    final host = address.type == InternetAddressType.IPv6
        ? '[${address.address}]'
        : address.address;
    final r = await _bounded('/usr/sbin/lsof', [
      '-nP',
      '-iTCP@$host:$clientPort',
      '-sTCP:ESTABLISHED',
      '-Fun',
    ]);
    // lsof exits 1 both for "nothing matched" and for errors; only output
    // that names this connection's server end proves the lookup saw it.
    if (r == null) return (uid: null, conclusive: false);
    int? uid;
    var sawServerEnd = false;
    for (final line in r.stdout.split('\n')) {
      if (line.startsWith('u')) uid = int.tryParse(line.substring(1));
      // The client's own socket: "<client addr>:<port>->..." (the
      // bridge's end of the same connection reads the other way round).
      if (line.startsWith('n$host:$clientPort->')) {
        return (uid: uid, conclusive: true);
      }
      if (line.startsWith('n') && line.endsWith('->$host:$clientPort')) {
        sawServerEnd = true;
      }
    }
    // The Bridge's own end was listed but no process of this account holds
    // the client end: whoever does belongs to another account (or the
    // connection is closing). Without the server end, nothing was seen.
    return (uid: null, conclusive: sawServerEnd);
  }

  /// The uid of the process the kernel's connection table names for the
  /// client end, or inconclusive. Used only after `lsof` saw the Bridge's end
  /// but no client process of this account.
  static Future<PeerOwner> netstatOwner(
    InternetAddress address,
    int clientPort,
  ) async {
    if (address.type != InternetAddressType.IPv4) {
      return (uid: null, conclusive: false);
    }
    final r = await _bounded('/usr/sbin/netstat', ['-anv', '-p', 'tcp']);
    if (r == null) return (uid: null, conclusive: false);
    final local = '${address.address}.$clientPort';
    for (final line in r.stdout.split('\n')) {
      final f = line.trim().split(RegExp(r'\s+'));
      if (f.length < 6 || f[3] != local || f[5] != 'ESTABLISHED') continue;
      final pid = RegExp(r':(\d+)\s').firstMatch('$line ')?.group(1);
      if (pid == null) return (uid: null, conclusive: false);
      final ps = await _bounded('/bin/ps', ['-o', 'uid=', '-p', pid]);
      final uid = int.tryParse(ps?.stdout.trim() ?? '');
      return (uid: uid, conclusive: uid != null);
    }
    return (uid: null, conclusive: false);
  }

  /// Runs [exe] for at most [lookupBound]; null when it could not run or did
  /// not finish in time (it is then killed).
  static Future<({String stdout, int exitCode})?> _bounded(
    String exe,
    List<String> args,
  ) async {
    final Process p;
    try {
      p = await Process.start(exe, args);
    } on ProcessException {
      return null;
    }
    final out = p.stdout.transform(systemEncoding.decoder).join();
    unawaited(p.stderr.drain<void>());
    try {
      final code = await p.exitCode.timeout(lookupBound);
      return (stdout: await out, exitCode: code);
    } on TimeoutException {
      p.kill(ProcessSignal.sigkill);
      return null;
    }
  }
}

/// One accepted TCP connection of a [TrackedConnections] listener.
class TrackedConnection {
  TrackedConnection._(this.address, this.port);
  final InternetAddress address;
  final int port;
  bool closed = false;
  Future<PeerIdentity>? _identity;
}

/// The live connections of one listener, by client address and port. A
/// connection is registered when accepted, before any of its requests is
/// read, and removed when its socket closes, so an entry always describes the
/// connection currently using that client port.
class TrackedConnections {
  final _live = <String, TrackedConnection>{};

  static String _key(InternetAddress a, int port) => '${a.address}|$port';

  final _byRequest = Expando<TrackedConnection>();

  /// Binds [req] to the connection it arrived on. Call it synchronously in
  /// the listener's request callback: the request's own socket is then still
  /// the one registered for its client port (a reused port belongs to a
  /// connection accepted later, after this one closed).
  void attach(HttpRequest req) {
    final ci = req.connectionInfo;
    final c = ci == null ? null : _live[_key(ci.remoteAddress, ci.remotePort)];
    if (c != null) _byRequest[req] = c;
  }

  /// The connection [req] arrived on, if [attach] bound it.
  TrackedConnection? of(HttpRequest req) => _byRequest[req];

  int get length => _live.length;

  Socket _add(Socket s) {
    final InternetAddress address;
    final int port;
    try {
      address = s.remoteAddress;
      port = s.remotePort;
    } on SocketException {
      return s;
    }
    final key = _key(address, port);
    final c = TrackedConnection._(address, port);
    _live[key]?.closed = true;
    _live[key] = c;
    void drop() {
      if (c.closed && !identical(_live[key], c)) return;
      c
        ..closed = true
        .._identity = null;
      if (identical(_live[key], c)) _live.remove(key);
    }

    // `Socket.done` does not complete when the HTTP server destroys a
    // connection; the end of its byte stream (or destroy) always comes.
    return _TrackedSocket(s, drop);
  }

  /// [server]'s connections, tracked, for [HttpServer.listenOn].
  ServerSocket track(ServerSocket server) => _TrackingServerSocket(server, this);
}

class _TrackingServerSocket extends Stream<Socket> implements ServerSocket {
  _TrackingServerSocket(this._inner, this._connections);
  final ServerSocket _inner;
  final TrackedConnections _connections;

  @override
  InternetAddress get address => _inner.address;

  @override
  int get port => _inner.port;

  @override
  Future<ServerSocket> close() async {
    await _inner.close();
    return this;
  }

  @override
  StreamSubscription<Socket> listen(
    void Function(Socket event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _inner.listen(
    (s) => onData?.call(_connections._add(s)),
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );
}

/// [Socket] as accepted, reporting when its connection ends.
class _TrackedSocket extends StreamView<Uint8List> implements Socket {
  _TrackedSocket(this._s, this._closed) : super(_s);
  final Socket _s;
  final void Function() _closed;

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _s.listen(
    onData,
    onError: (Object e, StackTrace st) {
      if (cancelOnError ?? false) _closed();
      if (onError is void Function(Object, StackTrace)) {
        onError(e, st);
      } else if (onError is void Function(Object)) {
        onError(e);
      }
    },
    onDone: () {
      _closed();
      onDone?.call();
    },
    cancelOnError: cancelOnError,
  );

  @override
  void destroy() {
    _closed();
    _s.destroy();
  }

  @override
  Future<void> close() {
    _closed();
    return _s.close();
  }

  @override
  InternetAddress get address => _s.address;
  @override
  int get port => _s.port;
  @override
  InternetAddress get remoteAddress => _s.remoteAddress;
  @override
  int get remotePort => _s.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _s.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _s.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _s.setRawOption(option);
  @override
  Encoding get encoding => _s.encoding;
  @override
  set encoding(Encoding value) => _s.encoding = value;
  @override
  Future<void> get done => _s.done;
  @override
  void add(List<int> data) => _s.add(data);
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _s.addError(error, stackTrace);
  @override
  Future<void> addStream(Stream<List<int>> stream) => _s.addStream(stream);
  @override
  Future<void> flush() => _s.flush();
  @override
  void write(Object? object) => _s.write(object);
  @override
  void writeAll(Iterable<Object?> objects, [String separator = '']) =>
      _s.writeAll(objects, separator);
  @override
  void writeCharCode(int charCode) => _s.writeCharCode(charCode);
  @override
  void writeln([Object? object = '']) => _s.writeln(object);
}
