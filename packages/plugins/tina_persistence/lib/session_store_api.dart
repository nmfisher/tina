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

/// The Wasm store uses file order for its row keys.
List<Map<String, Object?>> decodeWasmSessionLog(String text) {
  final rows = <Map<String, Object?>>[];
  for (final (index, line) in const LineSplitter().convert(text).indexed) {
    if (line.trim().isEmpty) continue;
    try {
      final row = jsonDecode(line);
      if (row is! Map<String, Object?> || row['id'] is! String ||
          !{'marker', 'entry', 'details'}.contains(row['t'])) {
        throw const FormatException('invalid session row');
      }
      rows.add({...row, '_key': rows.length + 1});
    } on FormatException {
      throw SessionStoreException('invalid Wasm session log at line ${index + 1}');
    }
  }
  return rows;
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

  /// Holes in the session's slice — corruption, by construction.
  List<StoreGap> checkGaps(String sessionId);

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
  for (final entry in activeLog(log.toList())) {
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
