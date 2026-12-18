import 'package:tina_persistence/tina_persistence.dart';

import 'package:tina_settings/tina_settings.dart';

import 'assembly.dart' show AssemblyWriter;

/// The native persistence over sqlite (see `persistence_seam.dart`).
///
/// A store opened here is a WRITER unless [readOnly] is set: it takes
/// the store's single-writer lease, and a second process is refused
/// with the holder's facts. Readers — listing, picking, replaying a
/// resumed session's settings — pass [readOnly] and take no lease, so
/// they work while a tina runs.
Object nativePersistenceOpenStore(String path, {bool readOnly = false}) {
  final store = SessionStore.open(path, readOnly: readOnly);
  return store;
}

Never nativePersistenceNoStore(String storePath) =>
    throw SessionStoreException('no session store at $storePath');

void nativePersistenceListSessions(Object writer, String storePath) {
  final store = SessionStore.open(storePath, readOnly: true);
  try {
    final sessions = store.list();
    if (sessions.isEmpty) {
      (writer as AssemblyWriter).writeln('no sessions in $storePath');
      return;
    }
    for (final s in sessions) {
      (writer as AssemblyWriter).writeln('${s.id}  ${s.entries} entries'
          '${s.title == null ? '' : '  ${s.title}'}');
    }
  } finally {
    store.close();
  }
}

void nativeRestoreSessionSettings(Object settings, Object store, String sessionId) {
  PersistencePlugin.restoreSettings(
      settings as ScopedSettings, (store as SessionStore).readEntries(sessionId));
}

String? nativeStoredSessionModel(Object store, String sessionId) =>
    (store as SessionStore)
        .list()
        .singleWhere((s) => s.id == sessionId)
        .model;

bool nativeSessionWasPersisted(Iterable<Object> plugins, String sessionId) =>
    plugins
        .whereType<PersistencePlugin>()
        .any((plugin) => plugin.store.list().any((row) => row.id == sessionId));

void nativeCloseStore(Object store) => (store as SessionStore).close();
