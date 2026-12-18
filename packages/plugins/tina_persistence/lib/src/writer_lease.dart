/// A store's single-writer lease: one small file beside the store, held
/// by one process at a time, so a second tina cannot join a session
/// silently — the cause behind the duplicated sequence numbers two
/// agents left in one session when both appended with their own
/// counters.
///
/// Why a file and not a SQLite claim: the store's own connection has to
/// stay free for its per-batch transactions (a held `BEGIN EXCLUSIVE`
/// and the log's `BEGIN IMMEDIATE` cannot share a connection, and a
/// second connection holding the writer slot would block the first
/// one's commits), and WAL readers in other processes — session
/// listing, history search — must keep working while a tina runs; an
/// exclusive claim would deny them. The sidecar costs nothing to
/// readers and carries the facts a refusal needs: pid, start, host.
///
/// Liveness is decided by heartbeat age — stale past three cadences —
/// or, on a host where a pid can be checked (Linux `/proc`), by a holder
/// that is provably gone, which is reclaimed at once. The heartbeat is
/// one ~150-byte rewrite (temp file renamed over) every cadence while
/// the store is open, never a store write, and it stops with the last
/// store that holds the lease. A killed holder's bytes are the OS's,
/// exactly like the store's own NORMAL-mode tail: `kill -9` never loses
/// them, only a power loss could — and then the age rule still ends in
/// a reclaim.
///
/// The lease is per process, not per connection: parent and child
/// sessions open their own connections to one file, and a second open
/// in the same process joins the lease this process holds. A holder
/// whose heartbeat finds a foreign lease in the file was deposed while
/// it lapsed (a suspended machine); it never writes over the new
/// holder, and the store it belongs to is poisoned so the deposed run
/// stops loudly instead of appending as a second writer.
library;

import 'dart:async';
import 'dart:io';

import '../session_store_api.dart';

/// How often the holder refreshes the lease; three of these without a
/// refresh make it stale.
const Duration writerLeaseCadence = Duration(seconds: 5);

/// Where the lease for the store at [storePath] lives.
String writerLeasePath(String storePath) => '$storePath.writer-lock';

/// Whether [pid] is alive on this host, where that can be told without
/// a process spawn: `/proc` on Linux, unknown elsewhere.
bool? _pidAliveOnThisHost(int pid) {
  if (!Platform.isLinux) return null;
  // PID 1 always exists while the system does; a pid that never existed
  // or has exited has no directory.
  return Directory('/proc/$pid').existsSync();
}

/// One process's hold on one store's lease. Owned by the store(s) opened
/// for writing on that path in this process; the first takes it, the
/// rest join, the last to close releases it.
final class WriterLease {
  WriterLease._(this.path, this._file, this._identity, this._cadence);

  /// The leases held in this process, by lease path AND identity. A
  /// process has one identity, so that is one heartbeat and one file per
  /// path however many stores share it; a test that plays a second
  /// process supplies a second identity and gets its own lease.
  static final _held = <String, WriterLease>{};

  /// The lease file's path.
  final String path;
  final File _file;
  final WriterLeaseIdentity _identity;
  final Duration _cadence;
  Timer? _timer;
  int _stores = 0;
  bool _released = false;

  LeaseHolder? _reclaimed;

  /// The holder whose stale lease this take reclaimed, when there was
  /// one — a run that died holding the store. Handed out once: to the
  /// first store opened on the lease (the session that resumes or
  /// starts on the reclaimed store), never again to the child sessions
  /// that join it.
  LeaseHolder? takeReclaimed() {
    final holder = _reclaimed;
    _reclaimed = null;
    return holder;
  }

  /// Set by every store on the lease before the first heartbeat can
  /// fire: a heartbeat that finds the lease taken away reports the new
  /// holder to each of them, once. A store poisons its link on that
  /// call; nothing further is written by any of them.
  final _lostListeners = <void Function(LeaseHolder holder)>[];
  void onLost(void Function(LeaseHolder holder) listener) =>
      _lostListeners.add(listener);

  int get _pid => _identity.pid ?? pid;
  String get _host => _identity.host ?? Platform.localHostname;
  DateTime _now() => (_identity.now ?? DateTime.now)().toUtc();
  String get _key => '$path\u0000$_pid\u0000$_host';

  /// Takes the lease for the store at [storePath] for this process, or
  /// joins the one this process already holds. A fresh lease naming
  /// another holder refuses with the facts and the way forward; a stale
  /// one — heartbeat older than three cadences, or a holder provably
  /// gone on this host — is reclaimed and handed out by [takeReclaimed].
  static WriterLease acquire(String storePath,
      {WriterLeaseIdentity identity = const WriterLeaseIdentity()}) {
    final path = writerLeasePath(storePath);
    final cadence = identity.cadence ?? writerLeaseCadence;
    final lease = WriterLease._(path, File(path), identity, cadence);
    final held = _held[lease._key];
    if (held != null) {
      held._stores++;
      return held;
    }
    final now = lease._now();
    final existing = lease._read();
    if (existing != null && !_isSameProcess(existing, lease)) {
      if (!_stale(existing, lease, now)) {
        final age = now.difference(existing.heartbeat);
        throw SessionStoreException(
            'session store $storePath is in use by another tina: pid '
            '${existing.pid}, holding it since '
            '${existing.started.toIso8601String()} '
            '(${existing.host}), heartbeat ${_ageText(age)} ago. Close '
            'that tina first; if it has already exited, wait '
            '${_durationText(cadence * 3)} and run again — a lease whose '
            'holder is gone is reclaimed automatically. There is no '
            'override flag: a live lease is never stolen.');
      }
      lease._reclaimed = existing;
    }
    lease._stores = 1;
    lease._write(now);
    lease._timer = Timer.periodic(cadence, (_) => lease._heartbeat());
    _held[lease._key] = lease;
    return lease;
  }

  /// The same process (pid and host) is "us": a lease this process
  /// wrote and later lost track of, or a pid reused by us — either way
  /// not a second writer.
  static bool _isSameProcess(LeaseHolder holder, WriterLease lease) =>
      holder.pid == lease._pid && holder.host == lease._host;

  static bool _stale(LeaseHolder holder, WriterLease lease, DateTime now) {
    // Three cadences without a beat is the threshold, inclusive: the
    // refusal tells a caller to wait exactly that long.
    if (now.difference(holder.heartbeat) >= lease._cadence * 3) return true;
    final alive = lease._identity.pidAlive ?? _pidAliveOnThisHost;
    // A pid means something only on its own host.
    return holder.host == lease._host && alive(holder.pid) == false;
  }

  LeaseHolder? _read() {
    try {
      return LeaseHolder.tryParse(_file.readAsStringSync());
    } on FileSystemException {
      return null;
    }
  }

  /// The lease's own facts as of [now].
  LeaseHolder _holder(DateTime now) => LeaseHolder(
      pid: _pid,
      started: _started ?? now,
      host: _host,
      heartbeat: now);

  DateTime? _started;

  void _write(DateTime now) {
    _started ??= now;
    final tmp = File('$path.tmp');
    tmp.writeAsStringSync('${_holder(now).encode()}\n', flush: true);
    tmp.renameSync(path);
  }

  void _heartbeat() {
    if (_released) return;
    final now = _now();
    // Ownership first: a foreign lease means this process was deposed
    // while its heartbeat lapsed. Never write over the new holder.
    final current = _read();
    if (current != null && !_isSameProcess(current, this)) {
      _timer?.cancel();
      _timer = null;
      for (final listener in _lostListeners) {
        listener(current);
      }
      return;
    }
    try {
      _write(now);
    } on FileSystemException {
      // The lease could not be refreshed (the directory vanished, the
      // disk is full). The store keeps its connection; staleness will
      // let a later opener take over, and the next beat retries.
    }
  }

  /// One store on this path closed. The last one releases: the heartbeat
  /// stops and the file goes — only if it is still ours to remove.
  void release() {
    if (_released) return;
    if (--_stores > 0) return;
    _released = true;
    _timer?.cancel();
    _timer = null;
    _held.remove(_key);
    final current = _read();
    if (current == null || _isSameProcess(current, this)) {
      try {
        _file.deleteSync();
      } on FileSystemException {
        // Already gone, or not ours to touch any more; nothing to do.
      }
    }
  }

  static String _ageText(Duration age) => _durationText(
      age.isNegative ? Duration.zero : age);

  static String _durationText(Duration d) {
    final seconds = d.inSeconds;
    if (seconds < 60) return '${seconds}s';
    return '${d.inMinutes}m${seconds % 60 == 0 ? '' : ' ${seconds % 60}s'}';
  }
}
