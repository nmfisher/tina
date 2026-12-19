/// The persistence plugin's session store over `tina_sqlite`.
///
/// One SQLite file, one `openTinaDatabase` (versioned, pragmas, rollback
/// on throw). One append-only entry-log table (`log_registry`) holds every
/// session's rows in one rowid order. Each **entry** row's payload names
/// its session — `slice: <session id>` — so a session's slice is the
/// registry row (`type: tina.session`, naming the session id) plus every
/// row that names it, wherever those rows sit in the file. Parent and
/// child sessions share one store file and interleave freely: a parent's
/// turn keeps appending after a child registered, and attribution puts
/// each row where it belongs. (The first cut read a slice as a contiguous
/// rowid run — "up to the next registry row" — which misfiled the parent's
/// post-spawn rows into the child's slice.)
///
/// The rowid order is the truth — there is no second counter to disagree
/// with, and the schema exposes no update and no delete, so deletion is
/// impossible by construction. A slice's rows must be strictly increasing
/// in rowid and their payload `seq`s must read 0, 1, 2, … in slice order
/// (`seq` travels inside the payload, so the check needs no store-side
/// counter); a violated run is corruption.
///
/// The payload is one JSON object per row — the same bytes the loop's
/// listeners publish and the same bytes a JSON Lines twin would hold
/// (`swapJsonLinesWithSqlite` pins that property in tina_sqlite's own
/// tests). Every call goes through the poison-pill guard: the first
/// failure poisons the link and every later call reports the original
/// cause, so a broken store fails loudly instead of silently dropping
/// entries.
///
/// Durability: this store opens its connection with
/// `PRAGMA synchronous=NORMAL` under WAL ([SessionStore.synchronous]) —
/// the one tina store that does. Committed entries survive any process
/// crash (`kill -9` too: the OS holds the pages); a power loss may lose
/// the turns committed since the last WAL sync — NORMAL syncs only at
/// checkpoints, and between them the data is the OS's to write back —
/// which for this insert-only log is a suffix of whole entries, never a
/// hole, never corruption. A resume replays those turns from their
/// recorded inputs; their remote side effects, though, may already have
/// happened. The fsync per appended batch that FULL cost was the dominant
/// per-entry write cost (the price is the disk's and the OS's:
/// `TinaSynchronous`, and the matrix in docs/persistence-durability.md);
/// every other store (grants, settings, channel checkpoints, memory)
/// keeps FULL.
///
/// Single writer: a writable open takes the store's writer lease
/// (`writer_lease.dart`, a sidecar file holding pid, start, host and a
/// heartbeat), so a second PROCESS is refused with the holder's facts
/// instead of appending with its own sequence counter — the cause
/// behind a session whose log carried duplicate `seq`s after two agents
/// shared it. Readers (`readOnly: true`) take no lease. The lease is
/// per process: a child session's connection joins the one its parent
/// took. A lease whose holder died is reclaimed by the next open and
/// named by [SessionStore.reclaimedLease]; a holder deposed while its
/// heartbeat lapsed finds out on the next beat and its link is poisoned.
library;

import '../session_store_api.dart';
export '../session_store_api.dart';
import 'dart:convert';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:sqlite3/sqlite3.dart' show Database;
import 'package:tina_core/tina_core.dart';
import 'package:tina_sqlite/tina_sqlite.dart';

// The lease is the native store's own; the wasm stub exports nothing
// of it (store.dart's conditional export carries this file only natively).
import 'writer_lease.dart';
export 'writer_lease.dart';

/// The link. Each persistence plugin owns its connection; [open] and
/// [close] bracket it. Parent and child connections can share a file.
final class SessionStore implements SessionStoreApi {
  SessionStore._(this.file, this._db, this._log, [this._writer, this._reclaimed]);

  /// The store file's path.
  final String file;

  final Database _db;
  bool _closed = false;
  final TinaEntryLog _log;

  /// The process's writer lease on this file, for a writable open of a
  /// file-backed store; null for a read-only open and for `:memory:`.
  final WriterLease? _writer;

  /// The holder whose stale lease this open reclaimed, when it did and
  /// this is the first store on that lease.
  final LeaseHolder? _reclaimed;

  /// The registry row's payload type.
  static const _markerType = 'tina.session';

  /// A slice recovery marker's payload type: names the session, the first
  /// dropped row and how many — the log's own account of what a resume
  /// repaired. The rows it drops stay in the file for an auditor; every
  /// reader honors the marker instead.
  static const _recoveryType = 'tina.recovery';

  /// The store file's schema version. Bump when the layout changes; the
  /// open step refuses anything newer than this code knows. Version 2:
  /// entry rows carry `slice`, so a session's slice is by attribution,
  /// not by contiguity — version 1 files (contiguous slices) are
  /// refused.
  static const schemaVersion = 2;

  /// This connection's durability level: NORMAL under WAL, the one tina
  /// store that does. The contract is `TinaSynchronous`; what it means for
  /// this log is stated once, in the library doc above.
  static const synchronous = TinaSynchronous.normal;

  /// Open (or create) the store at [path]. Never silently degrades: a
  /// file from a newer schema throws before anything is written.
  ///
  /// A writable open (the default) takes the store's single-writer
  /// lease (`writer_lease.dart`): a second PROCESS is refused with the
  /// holder's facts and the way forward, a stale lease is reclaimed and
  /// named by [reclaimedLease]; other connections in this process — a
  /// child session's — join the lease this process already holds.
  /// [readOnly] takes none: listing, picking and replaying never write
  /// session rows and must work while a tina runs. An in-memory store
  /// has no second process and no lease.
  static SessionStore open(String path,
      {bool readOnly = false,
      WriterLeaseIdentity lease = const WriterLeaseIdentity()}) {
    final Database db;
    try {
      db = openTinaDatabase(
        path,
        schemaVersion: schemaVersion,
        migrate: (d) => createEntryLogTable(d, table: 'log_registry'),
        synchronous: synchronous,
      );
    } on Object catch (e) {
      throw SessionStoreException('cannot open session store $path', e);
    }
    if (readOnly) db.execute('PRAGMA query_only=ON');
    WriterLease? writer;
    LeaseHolder? reclaimed;
    if (!readOnly && path != ':memory:') {
      try {
        writer = WriterLease.acquire(path, identity: lease);
      } on Object {
        // Refused: this connection must not outlive the refusal.
        db.close();
        rethrow;
      }
      // The first store on a reclaimed lease carries the fact; the
      // child sessions that join it do not.
      reclaimed = writer.takeReclaimed();
      // A heartbeat that finds the lease taken away poisons the link:
      // the deposed run's next write fails instead of becoming a second
      // writer — the same loud stop a broken store gets.
      final log = TinaEntryLog.attach(db, table: 'log_registry');
      writer.onLost((holder) => log.poison(StateError(
          'writer lease lost to pid ${holder.pid} '
          '(${holder.host}) while this run held the store')));
      return SessionStore._(path, db, log, writer, reclaimed);
    }
    return SessionStore._(
        path, db, TinaEntryLog.attach(db, table: 'log_registry'), writer);
  }

  @override
  LeaseHolder? get reclaimedLease => _reclaimed;

  Never _fail(String doing, Object e) =>
      throw SessionStoreException('session store $file failed while $doing', e);

  /// The live connection's `PRAGMA synchronous` (2 = FULL, 1 = NORMAL):
  /// what [open] actually set. For the tests that pin the contract; no
  /// caller needs it at runtime.
  @visibleForTesting
  int get synchronousPragma => _log.guard((d) =>
      d.select('PRAGMA synchronous').single['synchronous'] as int);

  Map<String, Object?> _payloadOf(SessionEntry e) =>
      Map<String, Object?>.of(e.toJson());

  bool _isMarker(Map<String, Object?> payload) =>
      payload['type'] == _markerType;

  /// Record a new session: appends the registry row that begins the
  /// session's slice. Returns the row's id. [details] rides on the same
  /// row — it is session-level fact, not log content — and comes back
  /// with [readDetails]. Optional initial [entries] commit atomically with
  /// registration; failure leaves neither the marker nor a partial history.
  int createSession(String id,
      {String? title,
      String? model,
      SessionDetails? details,
      List<SessionEntry> entries = const []}) {
    try {
      return _log.appendAll([
        {
          'type': _markerType,
          'session_id': id,
          if (title != null) 'title': title,
          if (model != null) 'model': model,
          if (details != null) 'details': details.toJson(),
        },
        for (final entry in entries) {'slice': id, ..._payloadOf(entry)},
      ]).first;
    } on Object catch (e) {
      _fail('recording session $id', e);
    }
  }

  /// Atomically add a converted snapshot. A repeat of the same source is a
  /// no-op, including after the imported session has accumulated newer turns.
  /// A different snapshot never overwrites or appends to an existing session.
  @override
  bool importSnapshot(
    String id, {
    required String fingerprint,
    required Map<String, Object?> provenance,
    required List<SessionEntry> entries,
    String? title,
  }) {
    final payloads = <String>[];
    for (var i = 0; i < entries.length; i++) {
      if (entries[i].seq != i)
        throw const FormatException('import sequence gap');
      final entry = decodePersistedEntry(entries[i].toJson());
      payloads.add(jsonEncode({'slice': id, ...entry.toJson()}));
    }
    final marker = jsonEncode({
      'type': _markerType,
      'session_id': id,
      if (title != null) 'title': title,
      'details': SessionDetails().toJson(),
      'legacy_import': {'fingerprint': fingerprint, ...provenance},
    });
    return _log.guardWrite((db) {
      final prior = db.select(
          "SELECT payload FROM log_registry WHERE json_extract(payload, '\$.type') = ? "
          "AND json_extract(payload, '\$.session_id') = ? ORDER BY id LIMIT 1",
          [_markerType, id]);
      if (prior.isNotEmpty) {
        final metadata = jsonDecode(prior.single['payload'] as String) as Map;
        if ((metadata['legacy_import'] as Map?)?['fingerprint'] == fingerprint)
          return false;
        throw FormatException(
            'destination $id already exists with a different source; use another store');
      }
      final insert =
          db.prepare('INSERT INTO log_registry (at, payload) VALUES (?, ?)');
      try {
        final at = DateTime.now().toUtc().toIso8601String();
        for (final payload in [marker, ...payloads]) {
          insert.execute([at, payload]);
        }
      } finally {
        insert.close();
      }
      return true;
    });
  }

  /// One session's stored details — depth, children in flight, tokens
  /// spent — as the registry row carries them. Defaults (all zero) when
  /// the row predates details. Unknown for a session this store has
  /// never heard of: that throws like every other read of a missing
  /// session.
  SessionDetails readDetails(String sessionId) {
    try {
      SessionDetails? found;
      for (final row in _log.readAll()) {
        final p = row.payload;
        if (_isMarker(p) && p['session_id'] == sessionId) {
          final d = p['details'];
          found = d is Map<String, dynamic>
              ? SessionDetails.fromJson(Map<String, Object?>.of(d))
              : SessionDetails();
        }
      }
      // The last marker row naming the session wins: details updates
      // append fresh marker rows, and the newest reading is the truth.
      if (found != null) return found;
      throw SessionStoreException(
          'session store $file has no session named $sessionId');
    } on SessionStoreException {
      rethrow;
    } on Object catch (e) {
      _fail('reading details of session $sessionId', e);
    }
  }

  /// Persist [details] for [sessionId]: one fresh marker row naming the
  /// same session (the log is append-only; nothing is updated in
  /// place). [readDetails] and the hosts' resume take the newest row,
  /// so this is an update by convention — and the registry stays a
  /// history, not a mutable cell.
  void updateDetails(String sessionId, SessionDetails details,
      {String? model}) {
    try {
      _log.append({
        'type': _markerType,
        'session_id': sessionId,
        'details': details.toJson(),
        if (model != null) 'model': model,
      });
    } on Object catch (e) {
      _fail('updating details of session $sessionId', e);
    }
  }

  /// Append entries to a session's slice, in order, one row per entry.
  /// The entries' own `seq` is untouched: it is the loop's position, and
  /// the store does not assign another sequence counter. Each row names its
  /// session (`slice`), so interleaved writers — a parent's turn and a
  /// child's spawn running through one file — stay attributed when
  /// readers come back.
  /// Each nonempty call is one transaction — every entry in it commits
  /// together, or none does — regardless of entry count; its durability
  /// level is [synchronous] (the library doc says what a power loss may
  /// cost).
  void append(String sessionId, List<SessionEntry> entries) {
    try {
      _log.appendAll([
        for (final e in entries) {'slice': sessionId, ..._payloadOf(e)},
      ]);
    } on Object catch (e) {
      _fail('appending to session $sessionId', e);
    }
  }

  /// One row per session, with latest metadata and entries counted by slice.
  /// Metadata updates and interleaved children do not create extra sessions.
  /// Rows a recovery marker dropped are not entries any more; the marker
  /// itself is the session's latest activity, like a details update.
  List<StoredSession> list() {
    try {
      final rows = _log.readAll();
      final dropped = _droppedRanges(rows);
      final sessions = <String, StoredSession>{};
      final counts = <String, int>{};
      final latest = <String, int>{};
      final savedAt = <String, DateTime?>{};
      final summaries = <String, String>{};
      for (final row in rows) {
        final payload = row.payload;
        if (_isMarker(payload)) {
          final id = payload['session_id'] as String;
          latest[id] = row.id;
          savedAt[id] = DateTime.tryParse(row.at);
          final previous = sessions[id];
          final details = payload['details'];
          sessions[id] = StoredSession(
            id: id,
            registryKey: previous?.registryKey ?? row.id,
            entries: 0,
            title: payload['title'] as String? ?? previous?.title,
            model: payload['model'] as String? ?? previous?.model,
            details: details is Map<String, dynamic>
                ? SessionDetails.fromJson(Map<String, Object?>.of(details))
                : previous?.details,
          );
        } else if (payload['slice'] case final String id) {
          if (isDroppedRow(row.id, dropped[id] ?? const [])) continue;
          latest[id] = row.id;
          savedAt[id] = DateTime.tryParse(row.at);
          counts[id] = (counts[id] ?? 0) + 1;
          if (!summaries.containsKey(id)) {
            String? text;
            if (payload['type'] == InputRecordedEntry.kindName) {
              text = payload['text'] as String?;
            } else if (payload['type'] == MessageAppendedEntry.kindName) {
              final message = payload['message'];
              if (message is Map && message['role'] == 'user') {
                final decoded =
                    Message.fromJson(Map<String, dynamic>.from(message));
                if (!decoded.isSynthetic)
                  text = decoded.content
                      .whereType<TextBlock>()
                      .map((b) => b.text)
                      .join('\n');
              }
            }
            final summary = text?.replaceAll(RegExp(r'\s+'), ' ').trim();
            if (summary != null && summary.isNotEmpty) {
              summaries[id] = String.fromCharCodes(summary.runes.take(160));
            }
          }
        } else if (_isRecovery(payload)) {
          // A recovery is activity for the session it repaired.
          final id = payload['session_id'] as String;
          latest[id] = row.id;
          savedAt[id] = DateTime.tryParse(row.at);
        }
      }
      return [
        for (final session in sessions.values)
          StoredSession(
            id: session.id,
            registryKey: session.registryKey,
            entries: counts[session.id] ?? 0,
            lastActivityKey: latest[session.id],
            title: session.title,
            model: session.model,
            details: session.details,
            lastSavedAt: savedAt[session.id],
            summary: summaries[session.id],
          )
      ];
    } on Object catch (e) {
      _fail('listing sessions', e);
    }
  }

  bool _isRecovery(Map<String, Object?> payload) =>
      payload['type'] == _recoveryType;

  /// Every recovery marker's dropped range, per session: from the first
  /// dropped row (inclusive) up to the marker's own rowid (exclusive) —
  /// rows the log appended after the recovery are live again.
  static Map<String, List<(int, int)>> _droppedRanges(
      Iterable<TinaLogEntry> rows) {
    final out = <String, List<(int, int)>>{};
    for (final row in rows) {
      final p = row.payload;
      if (p['type'] != _recoveryType || p['from_rowid'] is! int) continue;
      out.putIfAbsent('${p['session_id']}', () => []).add((p['from_rowid'] as int, row.id));
    }
    return out;
  }

  /// The id of the registry row that begins [sessionId]'s slice.
  int _registryKey(String sessionId) {
    for (final row in _log.readAll()) {
      final p = row.payload;
      if (_isMarker(p) && p['session_id'] == sessionId) return row.id;
    }
    throw SessionStoreException('session store $file has no session '
        'named $sessionId');
  }

  /// The raw rows of one session's slice, oldest first — the registry
  /// row itself plus every entry row that names the session. Rows sit
  /// wherever interleaved writers put them; attribution, not contiguity,
  /// assembles the slice. A resume or an auditor starts here. Rows a
  /// recovery marker dropped are not part of the slice.
  List<TinaLogEntry> readLog(String sessionId) {
    try {
      final rows = _log.readAll();
      final start = _registryKey(sessionId);
      final dropped = _droppedRanges(rows)['$sessionId'] ?? const <(int, int)>[];
      return [
        for (final row in rows)
          if (row.id >= start &&
              (row.id == start ||
                  (!_isMarker(row.payload) &&
                      row.payload['slice'] == sessionId &&
                      !isDroppedRow(row.id, dropped))))
            row,
      ];
    } on Object catch (e) {
      _fail('reading session $sessionId', e);
    }
  }

  /// One session's entries, decoded, oldest first. An unreadable payload
  /// throws — a log this code cannot read is never silently skimmed.
  List<SessionEntry> readEntries(String sessionId) {
    try {
      return [
        for (final row in readLog(sessionId))
          if (!_isMarker(row.payload))
            decodePersistedEntry(Map<String, Object?>.of(row.payload)),
      ];
    } on SessionStoreException {
      rethrow;
    } on Object catch (e) {
      _fail('decoding session $sessionId', e);
    }
  }

  /// Every broken run inside one session's slice. Empty means intact; a
  /// gap is corruption — WAL truncation on a crash can legitimately lose
  /// only the tail, never a middle. Two properties are checked: the
  /// slice's rowids are strictly increasing (rows of interleaved
  /// sessions interleave, so consecutive is not required), and the
  /// payload `seq`s read 0, 1, 2, … in slice order — the position check
  /// the doc promises, catchable without a store-side counter.
  List<StoreGap> checkGaps(String sessionId) {
    // Entry rows only: the registry row carries no seq and is not part
    // of the run. (Re-registration and details-update markers name the
    // session but carry no `slice`, so readLog never mixes them in.)
    final rows =
        readLog(sessionId).where((r) => !_isMarker(r.payload)).toList();
    final out = <StoreGap>[];
    var lastSeq = -1;
    for (var i = 0; i < rows.length; i++) {
      final seq = (rows[i].payload['seq'] as num?)?.toInt() ?? 0;
      if (seq != lastSeq + 1 || (i > 0 && rows[i].id <= rows[i - 1].id)) {
        out.add(StoreGap(i == 0 ? 0 : rows[i - 1].id, rows[i].id));
      }
      lastSeq = seq;
    }
    return out;
  }

  /// The live rows of one session's slice, as the shared classifier sees
  /// them: the store's rowid and the payload `seq`.
  List<({int key, int? seq})> _seqRun(String sessionId) => [
        for (final row in readLog(sessionId))
          if (!_isMarker(row.payload))
            (key: row.id, seq: (row.payload['seq'] as num?)?.toInt()),
      ];

  @override
  SliceCheck checkSlice(String sessionId) {
    try {
      return classifySeqRun(_seqRun(sessionId));
    } on SessionStoreException {
      rethrow;
    } on Object catch (e) {
      _fail('checking session $sessionId', e);
    }
  }

  /// Recovery appends ONE marker row in ONE transaction — atomic, so a
  /// crash during recovery leaves either the unrecovered slice intact
  /// (the next open recovers again) or the recovered one; never half.
  @override
  SliceRecovery? recoverSlice(String sessionId) {
    final check = checkSlice(sessionId);
    if (check.state == SliceState.clean) return null;
    if (!check.hasCleanPrefix) {
      throw SessionStoreException(
          'session $sessionId is corrupt beyond recovery: $check. The '
          'first entry already breaks the sequence, so there is no clean '
          'prefix to resume from; refusing rather than starting over.');
    }
    final live = _seqRun(sessionId);
    final recovery = SliceRecovery(
        kind: check.state,
        afterRowId: check.afterRowId!,
        fromRowId: check.irregularRowId!,
        droppedRows: live.length - check.cleanRows,
        at: DateTime.now().toUtc());
    try {
      _log.append({
        'type': _recoveryType,
        'session_id': sessionId,
        'from_rowid': recovery.fromRowId,
        'after_rowid': recovery.afterRowId,
        'dropped': recovery.droppedRows,
        'kind': recovery.kind.name,
        'at': recovery.at.toIso8601String(),
      });
    } on Object catch (e) {
      _fail('recovering session $sessionId', e);
    }
    return recovery;
  }

  /// Close the link. Every later call throws through the poison pill.
  /// A writable link releases its hold on the writer lease; the last
  /// store in this process on this file releases the lease itself.
  void close() {
    if (_closed) return;
    _closed = true;
    try {
      // A poisoned link closed its own handle when it died; closing it
      // again is not an error, it is over.
      if (!_log.isBroken) _db.close();
    } on Object catch (e) {
      _fail('closing', e);
    } finally {
      _writer?.release();
    }
  }
}
