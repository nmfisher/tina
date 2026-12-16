// The session store's durability contract: it is the one tina store that
// opens its connection with PRAGMA synchronous=NORMAL (under WAL), every
// other connection keeps the FULL default, and the append + reopen path
// reads back every entry exactly as before.
//
// Run: dart test
library;

import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
// Native-only suite (sqlite): the real store is bound directly so the
// raw-row readLog API resolves even when the analyzer serves the wasm
// stub leg of the conditional barrel.
import 'package:tina_persistence/src/store_io.dart';
import 'package:tina_sqlite/tina_sqlite.dart';

/// One finished turn, as the loop hands it to the persistence plugin.
List<SessionEntry> turnEntries(String turnId, String text, int from) => [
      TurnStartedEntry(turnId: turnId, at: '2026-01-01T00:00:00Z')
          .withSeq(from),
      InputRecordedEntry(turnId: turnId, text: text, at: 'a').withSeq(from + 1),
      MessageAppendedEntry(
        turnId: turnId,
        message: Message(role: Role.user, content: [TextBlock(text)]),
        at: 'a',
      ).withSeq(from + 2),
      MessageAppendedEntry(
        turnId: turnId,
        message: Message(role: Role.assistant, content: [TextBlock('reply')]),
        at: 'a',
      ).withSeq(from + 3),
      TurnEndedEntry(turnId: turnId, reason: TurnStopReason.complete)
          .withSeq(from + 4),
    ];

void main() {
  late Directory tmp;
  late String path;
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tina_store_normal_');
    path = '${tmp.path}/sessions.db';
  });
  tearDown(() {
    tmp.deleteSync(recursive: true);
  });

  test('the session store connects with synchronous=NORMAL', () {
    final store = SessionStore.open(path);
    addTearDown(store.close);
    expect(SessionStore.synchronous, TinaSynchronous.normal);
    expect(store.synchronousPragma, 1, reason: 'PRAGMA synchronous: 1 is NORMAL');
    // The level is a connection setting, so a fresh open of the same
    // store sets it again — nothing is remembered by the file.
    store.close();
    final again = SessionStore.open(path);
    addTearDown(again.close);
    expect(again.synchronousPragma, 1);
  });

  test('the level is the connection\'s, not the file\'s: another opener is FULL',
      () {
    final store = SessionStore.open(path);
    addTearDown(store.close);
    // A second connection to the SAME file, opened with the library
    // default (what every other tina store does), is FULL — the session
    // store's choice cannot leak into anyone else's writes.
    final other = openTinaDatabase(path,
        schemaVersion: SessionStore.schemaVersion, create: false);
    addTearDown(other.close);
    expect(other.select('PRAGMA synchronous').single['synchronous'], 2);
    expect(other.select('PRAGMA journal_mode').single['journal_mode'], 'wal');
    expect(store.synchronousPragma, 1);
  });

  test('append, close, reopen: every entry, in order, no gaps', () {
    final store = SessionStore.open(path);
    store.createSession('s', title: 'normal', model: 'p/m');
    var seq = 0;
    for (var turn = 0; turn < 25; turn++) {
      final entries = turnEntries('t-$turn', 'input $turn', seq);
      seq += entries.length;
      // Each append is its own transaction, as the persistence plugin
      // issues them: the shape a lost-since-last-sync tail would cut.
      store.append('s', entries);
    }
    store.updateDetails('s', SessionDetails(tokensSpent: 40));
    store.close();

    final reopened = SessionStore.open(path);
    addTearDown(reopened.close);
    final entries = reopened.readEntries('s');
    expect(entries.length, seq);
    expect([for (final e in entries) e.seq], List.generate(seq, (i) => i));
    expect(reopened.checkGaps('s'), isEmpty);
    expect(entries.whereType<TurnEndedEntry>().length, 25);
    expect(reopened.readDetails('s').tokensSpent, 40);
    expect(reopened.list().single.model, 'p/m');
  });

  test('a second session interleaved into the same file survives too', () {
    final store = SessionStore.open(path);
    store.createSession('parent');
    store.createSession('child', details: SessionDetails(depth: 1));
    store.append('parent', turnEntries('p0', 'parent input', 0));
    store.append('child', turnEntries('c0', 'child input', 0));
    store.append('parent', turnEntries('p1', 'parent again', 5));
    store.close();

    final reopened = SessionStore.open(path);
    addTearDown(reopened.close);
    expect(reopened.readEntries('parent').length, 10);
    expect(reopened.readEntries('child').length, 5);
    expect(reopened.checkGaps('parent'), isEmpty);
    expect(reopened.checkGaps('child'), isEmpty);
    expect(reopened.readDetails('child').depth, 1);
  });
}
