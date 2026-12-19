/// The single-writer lease: a second PROCESS cannot open a store for
/// writing while its holder lives; a holder that died is reclaimed and
/// named; the heartbeat is tiny, gated and ownership-checked; readers
/// take no lease; children join their parent's.
///
/// Two writers are played by two identities in one isolate — the lease
/// keys its per-process registry on identity, so a test can be the
/// other process without being one — with an injected clock and an
/// injected liveness probe for the staleness rules. Nothing here waits
/// on the production 5 s cadence: an identity that must beat carries a
/// fast one.
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
// The native store's own surface (the barrel's conditional export
// resolves to the wasm stub under the analyzer, as the other store
// tests note by importing the same way).
import 'package:tina_persistence/src/persistence_plugin.dart';
import 'package:tina_persistence/src/store_io.dart';
import 'package:tina_sqlite/tina_sqlite.dart' show TinaSqliteClosedException;

List<SessionEntry> turnEntries(String turnId, String text, int from) => [
      TurnStartedEntry(turnId: turnId, at: '2026-01-01T00:00:00Z')
          .withSeq(from),
      InputRecordedEntry(turnId: turnId, text: text, at: 'a')
          .withSeq(from + 1),
    ];

/// The clock every fake identity reads; each test sets it.
var clock = DateTime.utc(2026, 12, 18, 12);

/// Process A, alive, on the box the others are on.
WriterLeaseIdentity a({Duration? cadence, bool Function(int)? alive}) =>
    WriterLeaseIdentity(
        pid: 111, host: 'box', now: () => clock, cadence: cadence,
        pidAlive: alive);
/// Process B, told whether A's pid is alive ([alive]); [ahead] is how
/// far its clock reads past [clock].
WriterLeaseIdentity b(
        {Duration ahead = Duration.zero,
        bool Function(int)? alive = _alive}) =>
    WriterLeaseIdentity(
        pid: 222, host: 'box', now: () => clock.add(ahead), pidAlive: alive);
bool _alive(int _) => true;

late Directory tmp;
late String path;
String get leasePath => writerLeasePath(path);
File get leaseFile => File(leasePath);
LeaseHolder? holderOnDisk() => leaseFile.existsSync()
    ? LeaseHolder.tryParse(leaseFile.readAsStringSync())
    : null;

const beats = Duration(milliseconds: 40);

void main() {
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tina_writer_lease_');
    path = '${tmp.path}/sessions.db';
    clock = DateTime.utc(2026, 12, 18, 12);
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  test('a second process is refused with the holder facts and the way '
      'forward', () {
    final writer = SessionStore.open(path, lease: a());
    addTearDown(writer.close);
    writer.createSession('s', entries: turnEntries('t', 'one', 0));

    expect(
        () => SessionStore.open(path, lease: b()),
        throwsA(isA<SessionStoreException>().having((e) => e.message, 'message',
            stringContainsInOrder([
              'session store $path is in use by another tina',
              'pid 111',
              'holding it since ${clock.toIso8601String()}',
              '(box)',
              'heartbeat 0s ago',
              'Close that tina first',
              'wait 15s and run again',
              'reclaimed automatically',
              'never stolen',
            ]))));
    // The refusal changed nothing: the lease still names A, A still
    // writes, and the refused opener left no lease or temp behind.
    expect(holderOnDisk()!.pid, 111);
    expect(File('$leasePath.tmp').existsSync(), isFalse);
    writer.append('s', turnEntries('t', 'two', 2));
    expect(writer.readEntries('s'), hasLength(4));
  });

  test('a paused writer keeps its lock beyond three missed heartbeats', () {
    final writer = SessionStore.open(path, lease: a());
    addTearDown(writer.close);
    writer.createSession('s', entries: turnEntries('t', 'one', 0));
    expect(() => SessionStore.open(path, lease: b(ahead: const Duration(seconds: 16))),
        throwsA(isA<SessionStoreException>()));
    writer.append('s', turnEntries('t', 'two', 2));
    expect(writer.checkGaps('s'), isEmpty);
  });

  test('an abandoned lease is refused at 14s of silence and stale at 15s', () {
    final writer = SessionStore.open(path, lease: a());
    final abandoned = leaseFile.readAsStringSync();
    writer.close();
    leaseFile.writeAsStringSync(abandoned);

    expect(() => SessionStore.open(path, lease: b(ahead: const Duration(seconds: 14))),
        throwsA(isA<SessionStoreException>()));
    final taker = SessionStore.open(
        path, lease: b(ahead: const Duration(seconds: 15)));
    addTearDown(taker.close);
    expect(taker.reclaimedLease!.pid, 111,
        reason: 'three cadences without a beat: reclaimed');
  });

  test('a lease on another host is judged by age only: its pid means '
      'nothing here', () {
    final writer = SessionStore.open(path, lease: a());
    addTearDown(writer.close);
    // B is sure every pid is dead — but the holder is on another host
    // as far as B knows? No: same host. Give the holder another host.
    writer.close();
    final foreign = LeaseHolder(
        pid: 111, started: clock, host: 'elsewhere', heartbeat: clock);
    leaseFile.writeAsStringSync('${foreign.encode()}\n');
    expect(
        () => SessionStore.open(path, lease: b(alive: (_) => false)),
        throwsA(isA<SessionStoreException>()),
        reason: 'a dead-pid probe never crosses hosts');
    final byAge = SessionStore.open(
        path, lease: b(ahead: const Duration(seconds: 16), alive: (_) => false));
    addTearDown(byAge.close);
    expect(byAge.reclaimedLease!.host, 'elsewhere');
  });

  test('when a legacy writer replaces the heartbeat the holder is '
      'poisoned on its next beat and never overwrites the new lease',
      () async {
    final deposed = SessionStore.open(path, lease: a(cadence: beats));
    deposed.createSession('s', entries: turnEntries('t', 'one', 0));
    deposed.append('s', turnEntries('t', 'two', 2));

    // A legacy writer that does not participate in the guard.
    leaseFile.writeAsStringSync(LeaseHolder(
        pid: 222, host: 'box', started: clock, heartbeat: clock).encode());
    expect(holderOnDisk()!.pid, 222);

    // A's beat fires, finds B's lease, and stops A for good.
    await Future<void>.delayed(beats * 4);
    expect(holderOnDisk()!.pid, 222, reason: 'A did not write over B');
    expect(() => deposed.append('s', turnEntries('t', 'three', 4)),
        throwsA(isA<SessionStoreException>()
            .having((e) => e.cause, 'cause', isA<TinaSqliteClosedException>())
            .having((e) => '$e', 'text', contains('writer lease lost'))));
    expect(() => deposed.list(), throwsA(isA<SessionStoreException>()));
    deposed.close();
    final taker = SessionStore.open(path, lease: b());
    addTearDown(taker.close);
    taker.append('s', turnEntries('t', 'b', 4));
    expect(taker.readEntries('s'), hasLength(6));
  });

  test('the heartbeat refreshes the lease while idle, writes nothing to '
      'the store, and stays tiny', () async {
    final store = SessionStore.open(path, lease: a(cadence: beats));
    addTearDown(store.close);
    store.createSession('s', entries: turnEntries('t', 'one', 0));
    final before = holderOnDisk()!;
    expect(leaseFile.lengthSync(), lessThan(256));

    clock = clock.add(const Duration(seconds: 3));
    await Future<void>.delayed(beats * 4);
    final after = holderOnDisk()!;
    expect(after.pid, before.pid);
    expect(after.started, before.started, reason: 'the take time is stable');
    expect(after.heartbeat, clock,
        reason: 'the beat stamped the current clock');
    expect(leaseFile.lengthSync(), lessThan(256));
    expect(File('$leasePath.tmp').existsSync(), isFalse,
        reason: 'the rename leaves no temp behind');
    // Gated: beats never touch the store's own log.
    expect(store.list().single.entries, 2);
    expect(store.readEntries('s'), hasLength(2));
  });

  test('close releases the lease; the next open takes it cleanly', () {
    final writer = SessionStore.open(path, lease: a());
    expect(leaseFile.existsSync(), isTrue);
    writer.close();
    expect(leaseFile.existsSync(), isFalse);
    final next = SessionStore.open(path, lease: b());
    addTearDown(next.close);
    expect(next.reclaimedLease, isNull, reason: 'a clean take reclaims nobody');
    expect(holderOnDisk()!.pid, 222);
  });

  test('a child session in the same process joins the parent lease; the '
      'last one to close releases it', () {
    final parent = SessionStore.open(path);
    final child = SessionStore.open(path);
    expect(holderOnDisk()!.pid, pid);
    parent.close();
    expect(leaseFile.existsSync(), isTrue,
        reason: 'the child still holds the store');
    child.close();
    expect(leaseFile.existsSync(), isFalse);
  });

  test('a read-only open takes no lease and works while a writer holds '
      'the store', () {
    final writer = SessionStore.open(path, lease: a());
    addTearDown(writer.close);
    writer.createSession('s', entries: turnEntries('t', 'one', 0));

    final reader = SessionStore.open(path, readOnly: true, lease: b());
    addTearDown(reader.close);
    expect(reader.list().single.id, 's');
    expect(reader.readEntries('s'), hasLength(2));
    expect(reader.reclaimedLease, isNull);
    expect(holderOnDisk()!.pid, 111);
    expect(() => reader.createSession('other'), throwsA(isA<SessionStoreException>()));
  });

  test('an in-memory store takes no lease', () {
    final store = SessionStore.open(':memory:');
    addTearDown(store.close);
    store.createSession('s');
    expect(store.reclaimedLease, isNull);
  });

  test('a lease file this code did not write is no lease', () {
    leaseFile.writeAsStringSync('garbage that is not a lease');
    final store = SessionStore.open(path, lease: b());
    addTearDown(store.close);
    expect(store.reclaimedLease, isNull);
    expect(holderOnDisk()!.pid, 222);
  });

  group('through the persistence plugin', () {
    test('a second process resuming the session is refused, loudly', () {
      final writer = SessionStore.open(path, lease: a());
      addTearDown(writer.close);
      writer.createSession('s', entries: turnEntries('t', 'one', 0));

      expect(
          () => Host.start(
              HostConfig(
                providerFactory: (_) => _Scripted(),
                workingDirectory: tmp.path,
                plugins: [
                  PersistencePlugin(
                      openStore: () =>
                          SessionStore.open(path, lease: b())),
                ],
              ),
              sessionId: 's'),
          throwsA(isA<SessionStoreException>()
              .having((e) => e.message, 'message', contains('pid 111'))));
    });

    test('resuming on a dead holder reclaims, says so, and records it in '
        'the session log', () async {
      // A run recorded a session, then died holding the store: its
      // lease file outlived it (close would have removed it).
      final dead = SessionStore.open(path, lease: a());
      dead.createSession('s', entries: turnEntries('t', 'one', 0));
      dead.close();
      leaseFile.writeAsStringSync(
          '${LeaseHolder(pid: 111, started: clock, host: 'box', heartbeat: clock).encode()}\n');
      final terminal = _Recorder();
      final host = Host.resume(
        HostConfig(
          providerFactory: (_) => _Scripted(),
          workingDirectory: tmp.path,
          plugins: [
            PersistencePlugin(
                openStore: () =>
                    SessionStore.open(path, lease: b(alive: (_) => false)),
                terminal: terminal),
          ],
        ),
        's',
      );
      addTearDown(host.close);
      await host.send('hello');

      expect(terminal.lines.single, allOf(
        contains('session store $path: the previous run'),
        contains('pid 111'),
        contains('since ${clock.toIso8601String()}'),
        contains('stale writer lease was reclaimed'),
      ));
      final recovery = host.session.loop.log
          .whereType<PluginStateEntry>()
          .where((e) =>
              e.pluginId == 'tina/persistence' && e.stateKey == 'recovery')
          .single;
      expect(recovery.value!['kind'], 'writer_lease_reclaimed');
      expect((recovery.value!['lease'] as Map)['pid'], 111);
      // Persisted in the resumed session's own log, where a later
      // resume reads it back.
      final reader = SessionStore.open(path, readOnly: true);
      addTearDown(reader.close);
      final saved = reader.readEntries('s');
      expect(saved.whereType<PluginStateEntry>().map((e) => e.stateKey),
          contains('recovery'));
      expect(saved.length, greaterThan(2),
          reason: 'the prefix, the record, and the new turn');
    });
  });
}

final class _Recorder implements Terminal {
  final lines = <String>[];
  @override
  void writeln([String? line]) => lines.add(line ?? '');
  @override
  Future<String> ask(String prompt) async => '';
}

final class _Scripted extends LlmProvider {
  _Scripted() : super('scripted');
  @override
  Stream<StreamEvent> send(
          {required String system,
          required List<Message> messages,
          required List<ToolSchema> tools}) =>
      Stream.value(const MessageComplete(
          content: [TextBlock('ok')], stopReason: 'end_turn'));
  @override
  void close() {}
}
