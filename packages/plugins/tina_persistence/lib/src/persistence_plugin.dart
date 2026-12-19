import 'dart:convert';

import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_settings/tina_settings.dart';

import '../session_store_api.dart';
import 'store.dart';
import 'history_tools.dart';


/// Owns the session store and its log subscription. The application assembly
/// supplies an opener for the chosen location, including :memory: in tests.
/// [terminal], when the assembly has one, receives the session notices a
/// resume must show — a reclaimed writer lease, a recovered slice.
final class PersistencePlugin extends AgentPlugin {
  PersistencePlugin(
      {required this.openStore, this.settings, this.history, this.terminal});
  final SessionHistoryTools? history;
  final Terminal? terminal;

  @override
  List<ToolSchema> get tools => history?.tools ?? const [];

  @override
  void onPrompt(TurnContext context) => history?.onPrompt(context);
  final ScopedSettings? settings;
  void Function()? _stopSettings;
  String? _lastSettings;

  /// Interpret this plugin's own opaque snapshot before factories are built.
  static void restoreSettings(
          ScopedSettings settings, Iterable<SessionEntry> log) =>
      restoreSessionSettingsFromLog(settings, log);

  @override
  String get id => 'tina/persistence';

  @override
  int get order => -1000;

  final SessionStoreOpener openStore;
  SessionStoreApi? _store;
  SessionStoreApi get store =>
      _store ?? (throw StateError('persistence is closed'));
  int? registryKey;
  PluginSession? _session;
  AgentLoop? _loop;
  String? _lastDetails;
  String? _lastModel;
  int? _subscription;
  bool _saved = false;
  (Object, StackTrace)? _saveFailure;

  /// The writer lease this open reclaimed, if any — a previous run that
  /// died holding the store. Recorded into the session log at mount.
  LeaseHolder? _reclaimed;
  LeaseHolder? get reclaimedLease => _reclaimed;

  /// The slice recovery this resume performed, if any. Recorded into
  /// the session log at mount.
  SliceRecovery? _recovered;
  SliceRecovery? get recoveredSlice => _recovered;

  /// One recovery fact, as the plugin's own opaque state: the log's
  /// record of what resume repaired, readable back by a later resume.
  void _recordRecovery(AgentLoop loop, Map<String, Object?> value) {
    loop.stateWriter(id)(PluginStateEntry.snapshot(
        pluginId: id,
        stateKey: 'recovery',
        schemaVersion: 1,
        value: value,
        at: DateTime.now().toUtc().toIso8601String()));
  }

  @override
  SessionSeed? openSession(PluginSession session) {
    if (_session != null) throw StateError('persistence plugin already opened');
    _session = session;
    _store = openStore();
    history?.currentSessionId = session.id;
    history?.registerStore();
    // A lease this open reclaimed belonged to a run that died holding
    // the store. Say so where the user looks; the session's own log
    // gets the record once the loop is mounted (mountOn), so a later
    // resume knows the run before it ended abruptly.
    final reclaimed = store.reclaimedLease;
    if (reclaimed != null) {
      _reclaimed = reclaimed;
      terminal?.writeln('session store ${store.file}: the previous run '
          '(pid ${reclaimed.pid}, on ${reclaimed.host} since '
          '${reclaimed.started.toIso8601String()}) is gone; its stale '
          'writer lease was reclaimed.');
    }
    if (session.resuming) {
      // An irregular slice (a gap, or duplicate seqs from two writers)
      // recovers to its longest clean prefix instead of refusing: the
      // store records what it dropped, the user is told, the log keeps
      // the record. Only a slice with no clean prefix at all refuses.
      final recovery = store.recoverSlice(session.id);
      final log = store.readEntries(session.id);
      if (recovery != null) {
        _recovered = recovery;
        terminal?.writeln('session ${session.id}: recovered from '
            '${recovery.kind == SliceState.duplicate
                ? 'duplicate sequence numbers (two writers appended to '
                    'one session)'
                : 'a gap in the sequence (entries missing)'} — dropped '
            '${recovery.droppedRows} '
            '${recovery.droppedRows == 1 ? 'entry' : 'entries'} from row '
            '${recovery.fromRowId} on; resumed from ${log.length} clean '
            '${log.length == 1 ? 'entry' : 'entries'}.');
      }
      final details = store.readDetails(session.id);
      _lastDetails = jsonEncode(details.toJson());
      _lastModel = store.list().singleWhere((s) => s.id == session.id).model;
      _saved = true;
      return SessionSeed(log: log, details: details, model: _lastModel);
    }
    if (store.list().any((saved) => saved.id == session.id)) {
      throw SessionStoreException(
          'session ${session.id} already exists; resume it instead');
    }
    _lastDetails = jsonEncode(session.details.toJson());
    _lastModel = session.model;
    return null;
  }

  /// Persist the session marker before its first turn. ACP's `session/new`
  /// returns an id the client may load or list before prompting; ordinary
  /// CLI sessions keep their lazy first-write behavior.
  void registerEmptySession() {
    if (_saved || _loop == null) return;
    _saveEntries(const []);
  }

  @override
  void mountOn(AgentLoop loop) {
    history?.mountOn(loop);
    _loop = loop;
    final scoped = settings;
    if (scoped != null) {
      _lastSettings = jsonEncode(scoped.layer(SettingScope.session));
      final record = loop.stateWriter(id);
      _stopSettings = scoped.listen(() {
        final overrides = scoped.layer(SettingScope.session);
        final encoded = jsonEncode(overrides);
        if (_lastSettings == encoded) return;
        _lastSettings = encoded;
        record(PluginStateEntry.snapshot(
            pluginId: id,
            stateKey: 'settings',
            schemaVersion: 1,
            value: {'overrides': overrides},
            at: DateTime.now().toUtc().toIso8601String()));
      });
    }
    // Runtime enablement also saves activity already recorded in memory.
    if (!_saved && loop.log.isNotEmpty) {
      _saveEntries(loop.log);
    }
    _subscription = loop.subscribeBatches((entries, event) {
      if (event != LogEvent.appended) return;
      _saveEntries(entries);
    });
    // After the subscription, so the records themselves persist.
    final reclaimed = _reclaimed;
    if (reclaimed != null) {
      _recordRecovery(loop, {
        'kind': 'writer_lease_reclaimed',
        'lease': reclaimed.toJson(),
      });
    }
    final recovered = _recovered;
    if (recovered != null) {
      _recordRecovery(loop, {
        'kind': 'slice_recovered',
        // The marker's own fields, under their names; its `kind` is the
        // irregularity, which this record names separately.
        'irregularity': recovered.kind.name,
        ...recovered.toJson()..remove('kind'),
      });
    }
  }

  void _checkSaveFailure() {
    if (_saveFailure case final failure?) {
      Error.throwWithStackTrace(failure.$1, failure.$2);
    }
  }

  void _saveEntries(List<SessionEntry> entries) {
    _checkSaveFailure();
    try {
      final session = _session!;
      if (_saved) {
        store.append(session.id, entries);
      } else {
        registryKey = store.createSession(session.id,
            title: session.title,
            model: session.model,
            details: session.details,
            entries: entries);
        // Registration and initial history succeeded in the same transaction.
        _saved = true;
        _lastDetails = jsonEncode(session.details.toJson());
        _lastModel = session.model;
      }
    } catch (error, stack) {
      // Even a serialization error must stop future writes: the in-memory
      // log now contains an entry that this connection did not persist.
      _saveFailure = (error, stack);
      rethrow;
    }
  }

  @override
  void sessionChanged(PluginSession session) {
    _checkSaveFailure();
    final encoded = jsonEncode(session.details.toJson());
    if (!_saved) return;
    if (encoded == _lastDetails && session.model == _lastModel) return;
    store.updateDetails(session.id, session.details, model: session.model);
    _lastModel = session.model;
    _lastDetails = encoded;
  }

  @override
  void closeSession() {
    history?.close();
    _stopSettings?.call();
    _stopSettings = null;
    final subscription = _subscription;
    if (subscription != null) _loop?.unsubscribe(subscription);
    _subscription = null;
    _loop = null;
    final opened = _store;
    _store = null;
    opened?.close();
  }
}
