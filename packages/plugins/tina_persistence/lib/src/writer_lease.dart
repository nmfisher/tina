/// One writer per native store. An exclusive SQLite transaction on
/// a separate, stable guard file leaves the store free for per-batch
/// transactions and concurrent WAL readers. The OS keeps the lock while
/// the writer is paused and releases it on process death. Never rename
/// or unlink the guard, even when the last writer closes.
///
/// A separate, replaceable heartbeat file identifies the holder for
/// diagnostics and compatibility with older releases. Reclaim a stale
/// heartbeat only after taking the guard. If a legacy writer replaces
/// the heartbeat, poison every store sharing this lease on the next beat.
///
/// Parent and child sessions in the same isolate share one lease until
/// the last connection closes.
library;

import 'dart:async';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';

import '../session_store_api.dart';

/// Three missed refreshes make an unguarded heartbeat stale.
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
  late final Database _guard;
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
    final path = writerLeasePath(File(storePath).resolveSymbolicLinksSync());
    final cadence = identity.cadence ?? writerLeaseCadence;
    final lease = WriterLease._(path, File(path), identity, cadence);
    final held = _held[lease._key];
    if (held != null) {
      held._stores++;
      return held;
    }
    // Serialize even the initial read/check/write. SQLite also arbitrates
    // distinct handles in this process (for example, separate isolates).
    final guard = sqlite3.open('$path.guard');
    try {
      final now = lease._now();
      try {
        guard.execute('BEGIN EXCLUSIVE');
      } on SqliteException catch (e) {
        if (e.resultCode != 5 && e.resultCode != 6) rethrow;
        lease._refuse(storePath, lease._read(), now);
      }
      final existing = lease._read();
      if (existing != null && !_isSameProcess(existing, lease)) {
        if (!_stale(existing, lease, now)) {
          lease._refuse(storePath, existing, now);
        }
        lease._reclaimed = existing;
      }
      lease._guard = guard;
      lease._stores = 1;
      lease._write(now);
      lease._timer = Timer.periodic(cadence, (_) => lease._heartbeat());
      _held[lease._key] = lease;
      return lease;
    } catch (_) {
      guard.close();
      rethrow;
    }
  }

  Never _refuse(String storePath, LeaseHolder? holder, DateTime now) {
    final facts = holder == null
        ? ''
        : ': pid ${holder.pid}, holding it since '
          '${holder.started.toIso8601String()} (${holder.host}), '
          'heartbeat ${_ageText(now.difference(holder.heartbeat))} ago';
    throw SessionStoreException(
        'session store $storePath is in use by another tina$facts. Close '
        'that tina first; if it has already exited, wait '
        '${_durationText(_cadence * 3)} and run again — a lease whose '
        'holder is gone is reclaimed automatically. There is no '
        'override flag: a live lease is never stolen.');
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
      // disk is full). The guard still holds and the next beat retries.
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
    try {
      final current = _read();
      if (current == null || _isSameProcess(current, this)) {
        _file.deleteSync();
      }
    } on FileSystemException {
      // A stale heartbeat can be reclaimed later.
    } finally {
      _guard.close();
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
