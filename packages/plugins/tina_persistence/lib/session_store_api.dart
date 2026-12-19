/// The session-store contract, with no sqlite anywhere: the interface
/// the persistence plugin consumes, the portable value types every
/// implementation shares, and the settings-replay helper.
///
/// `store.dart`'s sqlite-backed [SessionStore] implements this natively;
/// a wasm composition root implements it over preopened files. This
/// library must stay importable where `dart:ffi` cannot go: its import
/// graph is `tina_core`, `tina_settings` and nothing else.
library;

import 'dart:convert';

import 'package:tina_core/tina_core.dart';
import 'package:tina_settings/tina_settings.dart'
    show ScopedSettings, SettingScope;

/// The store link failed — at open, at write, or mid-read. The host does
/// not swallow this: a store that cannot persist must stop the session
/// loudly, because a session that lies about durability is worse than
/// none.
final class SessionStoreException implements Exception {
  const SessionStoreException(this.message, [this.cause]);

  final String message;

  /// The underlying error, when there was one.
  final Object? cause;

  @override
  String toString() =>
      'SessionStoreException: $message${cause == null ? '' : ' ($cause)'}';
}

/// One session the store knows about.
final class StoredSession {
  const StoredSession({
    required this.id,
    required this.registryKey,
    required this.entries,
    int? lastActivityKey,
    this.title,
    this.model,
    this.details,
    this.lastSavedAt,
    this.summary,
  }) : lastActivityKey = lastActivityKey ?? registryKey;

  /// The session id the host started it with.
  final String id;

  /// The registry row where the session's slice begins.
  final int registryKey;

  /// Most recent registry, metadata or entry row for this session. Row order
  /// reflects local activity, including appends to a resumed conversation.
  final int lastActivityKey;

  /// How many log rows follow the registry row (a lower bound while the
  /// session is still running in another process: this reader sees the
  /// rows committed when it read).
  final int entries;

  /// The title given at creation, when there was one.
  final String? title;
  final String? model;

  /// Timestamp of the latest committed registry, metadata or entry row.
  /// Derived from the existing SQLite log, so older stores need no migration.
  final DateTime? lastSavedAt;

  /// A short preview of the first user input, independent of generated output.
  final String? summary;

  /// The session's counters (depth, children in flight, tokens spent)
  /// as the registry row carries them, or null when the row predates
  /// details.
  final SessionDetails? details;

  @override
  String toString() => 'StoredSession($id, $entries entries'
      '${title == null ? '' : ', $title'})';
}

/// The Wasm store uses file order for its row keys. A recovery line
/// (`t: recovery`) is a slice's recovery marker: rows of that session
/// from `from` up to the marker are dropped.
List<Map<String, Object?>> decodeWasmSessionLog(String text) {
  final rows = <Map<String, Object?>>[];
  for (final (index, line) in const LineSplitter().convert(text).indexed) {
    if (line.trim().isEmpty) continue;
    try {
      final row = jsonDecode(line);
      if (row is! Map<String, Object?> ||
          row['id'] is! String ||
          !{'marker', 'entry', 'details', 'recovery'}.contains(row['t'])) {
        throw const FormatException('invalid session row');
      }
      rows.add({...row, '_key': rows.length + 1});
    } on FormatException {
      throw SessionStoreException('invalid Wasm session log at line ${index + 1}');
    }
  }
  return rows;
}

/// The Wasm store's dropped ranges for [sessionId]: every recovery
/// marker's `from` (inclusive) up to the marker's own key (exclusive).
/// Rows of the session inside any range are not part of its slice.
List<(int, int)> wasmDroppedRanges(
    Iterable<Map<String, Object?>> rows, String sessionId) => [
      for (final row in rows)
        if (row['t'] == 'recovery' &&
            row['id'] == sessionId &&
            row['from'] is int)
          (row['from'] as int, (row['_key'] as num).toInt()),
    ];

/// Whether [key] falls in one of the dropped [ranges].
bool isDroppedRow(int key, List<(int, int)> ranges) =>
    ranges.any((range) => key >= range.$1 && key < range.$2);

/// The Wasm rows a reader of the store should see: every marker,
/// details and recovery line, and only the entry lines no recovery
/// marker of their session dropped.
List<Map<String, Object?>> liveWasmRows(List<Map<String, Object?>> rows) {
  final ranges = <String, List<(int, int)>>{};
  return [
    for (final row in rows)
      if (row['t'] != 'entry' ||
          !isDroppedRow(
              (row['_key'] as num).toInt(),
              ranges.putIfAbsent('${row['id']}',
                  () => wasmDroppedRanges(rows, row['id'] as String))))
        row,
  ];
}

List<StoredSession> listWasmSessions(List<Map<String, Object?>> rows) {
  final markers = <String, Map<String, Object?>>{};
  final last = <String, Map<String, Object?>>{};
  final metadata = <String, Map<String, Object?>>{};
  final counts = <String, int>{};
  for (final row in rows) {
    final id = row['id'] as String;
    last[id] = row;
    switch (row['t']) {
      case 'marker':
        markers.putIfAbsent(id, () => row);
      case 'details':
        metadata[id] = row;
      case 'entry':
        counts.update(id, (value) => value + 1, ifAbsent: () => 1);
    }
  }
  return [
    for (final MapEntry(key: id, value: marker) in markers.entries)
      StoredSession(
        id: id,
        registryKey: marker['_key'] as int,
        lastActivityKey: last[id]!['_key'] as int,
        entries: counts[id] ?? 0,
        title: marker['title'] as String?,
        model: (metadata[id]?['model'] ?? marker['model']) as String?,
        details: switch (metadata[id]?['details'] ?? marker['details']) {
          final Map<String, Object?> details => SessionDetails.fromJson(details),
          _ => null,
        },
        lastSavedAt: DateTime.tryParse(last[id]!['at'] as String? ?? ''),
      ),
  ];
}

/// A run of rowids that is not consecutive inside one session's slice.
final class StoreGap {
  const StoreGap(this.afterId, this.beforeId);

  /// The rowid before the hole.
  final int afterId;

  /// The rowid after the hole.
  final int beforeId;

  @override
  String toString() => 'gap: no rows between $afterId and $beforeId';
}

/// What a session's `seq` run looks like in store order: intact, or
/// irregular from one row on. A slice's rows must read 0, 1, 2, … — a
/// row that jumps AHEAD of the run means rows are missing (a gap); one
/// that repeats or goes BACK means two writers appended their own
/// counters (a duplicate). Both used to be reported as one "gap".
enum SliceState { clean, gap, duplicate }

/// The verdict on one session's slice: its state and, when irregular,
/// where the longest clean prefix ends — the first irregular row ends
/// it, and everything from there on is what a recovery drops.
final class SliceCheck {
  const SliceCheck({
    required this.state,
    required this.cleanRows,
    this.irregularRowId,
    this.afterRowId,
    this.irregularSeq,
    this.expectedSeq,
  });

  final SliceState state;

  /// Rows in the clean prefix: every row when clean.
  final int cleanRows;

  /// The first irregular row's store key (rowid, line key); null when
  /// clean.
  final int? irregularRowId;

  /// The clean prefix's last row key; null when the prefix is empty.
  final int? afterRowId;

  /// The irregular row's `seq`, and the one the run expected there.
  final int? irregularSeq;
  final int? expectedSeq;

  /// Whether a recovery has anything to keep: a clean slice, or one
  /// whose irregularity is not its very first row.
  bool get hasCleanPrefix => state == SliceState.clean || cleanRows > 0;

  @override
  String toString() => switch (state) {
        SliceState.clean => 'clean ($cleanRows rows)',
        SliceState.gap => 'gap at row $irregularRowId: seq $irregularSeq '
            'where $expectedSeq was expected; $cleanRows clean rows before it',
        SliceState.duplicate => 'duplicate at row $irregularRowId: seq '
            '$irregularSeq where $expectedSeq was expected; $cleanRows clean '
            'rows before it',
      };
}

/// Walks a slice's rows in store order ([key]: the store's own row
/// identity; [seq]: the row's payload `seq`, null read as 0, as the
/// stores always have). The verdict is the FIRST irregularity — the
/// longest clean prefix ends right before it — or clean. Shared by every
/// store: the slice semantics are the contract's, not the medium's.
SliceCheck classifySeqRun(List<({int key, int? seq})> rows) {
  for (var i = 0; i < rows.length; i++) {
    final seq = rows[i].seq ?? 0;
    if (seq != i) {
      return SliceCheck(
        state: seq > i ? SliceState.gap : SliceState.duplicate,
        cleanRows: i,
        irregularRowId: rows[i].key,
        afterRowId: i == 0 ? null : rows[i - 1].key,
        irregularSeq: seq,
        expectedSeq: i,
      );
    }
  }
  return SliceCheck(state: SliceState.clean, cleanRows: rows.length);
}

/// What a slice recovery did: kept the longest clean prefix, dropped
/// the rest. The store records it as a recovery marker — the log's own
/// account of what resume repaired.
final class SliceRecovery {
  const SliceRecovery({
    required this.kind,
    required this.afterRowId,
    required this.fromRowId,
    required this.droppedRows,
    required this.at,
  });

  /// What the first dropped row was: a missing-seq run or a repeated one.
  final SliceState kind;

  /// The last kept row's store key; the prefix ends here.
  final int afterRowId;

  /// The first dropped row's store key.
  final int fromRowId;

  /// How many rows the recovery dropped.
  final int droppedRows;

  final DateTime at;

  Map<String, Object?> toJson() => {
        'kind': kind.name,
        'after_rowid': afterRowId,
        'from_rowid': fromRowId,
        'dropped': droppedRows,
        'at': at.toUtc().toIso8601String(),
      };
}

/// Who holds a store's writer lease: the facts a refusal names and a
/// reclaim records. Pure data with a one-line JSON codec, so every
/// composition that takes leases writes the same bytes beside the same
/// store — the native sqlite store today; a wasm adopter would write
/// the same file and the two would honor each other's lease.
final class LeaseHolder {
  const LeaseHolder(
      {required this.pid,
      required this.started,
      required this.host,
      required this.heartbeat});

  /// The holding process.
  final int pid;

  /// When the holder took the lease (UTC).
  final DateTime started;

  /// The machine the holder runs on — a pid means nothing elsewhere.
  final String host;

  /// The holder's last heartbeat (UTC); its age is how a lease goes stale.
  final DateTime heartbeat;

  Map<String, Object?> toJson() => {
        'pid': pid,
        'started': started.toUtc().toIso8601String(),
        'host': host,
        'heartbeat': heartbeat.toUtc().toIso8601String(),
      };

  /// The lease file's whole content: one JSON line.
  String encode() => jsonEncode({'tina_writer_lease': 1, ...toJson()});

  /// Parses a lease file's content. Null when it is not a lease this
  /// codec wrote — another format, a truncated write, junk — which a
  /// taker treats as no lease rather than guess at a holder.
  static LeaseHolder? tryParse(String text) {
    try {
      final json = jsonDecode(text);
      if (json is! Map<String, dynamic> ||
          json['tina_writer_lease'] != 1 ||
          json['pid'] is! int) {
        return null;
      }
      final started = DateTime.tryParse('${json['started']}');
      final heartbeat = DateTime.tryParse('${json['heartbeat']}');
      if (started == null || heartbeat == null) return null;
      return LeaseHolder(
          pid: json['pid'] as int,
          started: started,
          host: '${json['host']}',
          heartbeat: heartbeat);
    } on FormatException {
      return null;
    }
  }
}

/// How a lease sees itself, the clock and liveness. Pure, so the
/// no-`dart:io` stub stays shape-compatible; the native lease fills the
/// nulls from the real process, and tests supply a second process's.
final class WriterLeaseIdentity {
  const WriterLeaseIdentity(
      {this.pid, this.host, this.now, this.pidAlive, this.cadence});

  /// This process's pid; null means the real one.
  final int? pid;

  /// This machine's name; null means the real one.
  final String? host;

  /// The clock the lease stamps and judges heartbeats by; null means
  /// wall time.
  final DateTime Function()? now;

  /// Whether a pid is alive on this host, where that can be told. Null
  /// means unknown: staleness by heartbeat age decides. A `false` makes
  /// that holder stale at once; a `true` never overrides the age rule.
  final bool Function(int pid)? pidAlive;

  /// The heartbeat cadence; null means the production [writerLeaseCadence]
  /// (5 s). A test plays a beat in milliseconds.
  final Duration? cadence;
}

/// The store surface the persistence plugin uses. One store owns one
/// file; [createSession] registers a session (with its first entries),
/// [append] extends it, [updateDetails] revises its metadata, and the
/// readers serve resume and listing. Implementations keep the slice
/// semantics: strictly increasing store order, a session's `seq` run
/// reads 0, 1, 2, ….
abstract interface class SessionStoreApi {
  /// The store file's path (store-native string).
  String get file;

  /// The holder whose stale lease this open reclaimed, when it did: a
  /// run that died holding the store, and this open took over. Null on a
  /// clean take, on a read-only open (readers take no lease) and on
  /// stores that take none (an in-memory store; a composition without
  /// the lease yet).
  LeaseHolder? get reclaimedLease;

  /// Register [id] with its first [entries], returning the registry key.
  int createSession(String id,
      {String? title,
      String? model,
      SessionDetails? details,
      List<SessionEntry> entries = const []});

  /// Extend the session's slice; entries must continue its `seq` run.
  void append(String sessionId, List<SessionEntry> entries);

  /// Revise the session's stored details and model.
  void updateDetails(String sessionId, SessionDetails details,
      {String? model});

  /// Every session in the store, with its entry count.
  List<StoredSession> list();

  /// The session's entries in order.
  List<SessionEntry> readEntries(String sessionId);

  /// Holes in the session's slice — corruption, by construction. Every
  /// irregularity of the live rows (a recovered slice reads clean).
  List<StoreGap> checkGaps(String sessionId);

  /// The slice's verdict: clean, or where its first gap / duplicate
  /// sits and how long the clean prefix is.
  SliceCheck checkSlice(String sessionId);

  /// Recovery of an irregular slice: keeps the longest clean prefix and
  /// drops everything from the first irregular row on — the log is
  /// insert-only, so "drops" means a recovery marker every reader
  /// honors, never a delete; the rows stay for an auditor. Returns what
  /// was dropped, null when the slice is already clean. Throws when
  /// there is no clean prefix to keep: refusal is the last resort.
  SliceRecovery? recoverSlice(String sessionId);

  /// The session's stored details.
  SessionDetails readDetails(String sessionId);

  /// Import a legacy snapshot as a new session. Returns true when the rows
  /// were written, false when the same fingerprint was already imported
  /// (idempotent re-run). Native sqlite does the write; a wasm stub store
  /// refuses — the wasm session store is injected, never imported into.
  bool importSnapshot(String id,
      {required String fingerprint,
      required Map<String, Object?> provenance,
      required List<SessionEntry> entries,
      String? title});

  /// Release the store's resources.
  void close();
}

/// Opens a store: the injection point an assembly passes to the plugin.
typedef SessionStoreOpener = SessionStoreApi Function();

/// Interpret the persistence plugin's own settings snapshot before
/// factories are built: replay the session-scoped settings overrides a
/// persisted session carried. (The sqlite plugin's static
/// `restoreSettings` delegates here — one definition, both stores.)
void restoreSessionSettingsFromLog(
    ScopedSettings settings, Iterable<SessionEntry> log) {
  PluginStateEntry? snapshot;
  // Assembly reads settings before the writable plugin records recovery.
  // Apply cuts and overrides only within the same clean prefix it keeps.
  var expected = 0;
  final prefix = log.takeWhile((entry) => entry.seq == expected++).toList();
  for (final entry in activeLog(prefix)) {
    if (entry is PluginStateEntry &&
        entry.pluginId == 'tina/persistence' &&
        entry.stateKey == 'settings') snapshot = entry;
  }
  if (snapshot == null) return;
  if (snapshot.schemaVersion != 1) {
    throw const FormatException('Unsupported session settings version');
  }
  final values = snapshot.value?['overrides'] as Map? ?? {};
  settings.backend
      .write(SettingScope.session, Map<String, Object?>.from(values));
  settings.reload();
}

/// Read-time normalization only. Historical database rows are never rewritten.
/// Payload schemas remain the responsibility of the owning plugin's codec.
SessionEntry decodePersistedEntry(Map<String, dynamic> json) {
  final owner = switch (json['type']) {
    'plan_changed' => ('tina/plans', 'plan'),
    'goal_changed' => ('tina/goals', 'goal'),
    'workflow_run' => ('tina/workflows', 'last-run'),
    'mode_changed' => ('tina/mode', 'permission-mode'),
    _ => null,
  };
  if (owner == null) return SessionEntry.fromJson(json);
  final value = Map<String, dynamic>.from(json)
    ..remove('type')
    ..remove('seq')
    ..remove('at');
  if (json['type'] == 'mode_changed' && value['mode'] == 'normal')
    value['mode'] = 'ask';
  return PluginStateEntry.snapshot(
      pluginId: owner.$1,
      stateKey: owner.$2,
      schemaVersion: 1,
      value: value,
      seq: json['seq'] as int? ?? 0,
      at: json['at'] as String? ?? '');
}
