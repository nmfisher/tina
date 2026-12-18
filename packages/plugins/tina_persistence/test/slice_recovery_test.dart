/// Slice recovery: a session whose `seq` run is irregular — a gap
/// (missing entries) or duplicates (two writers, two counters) — no
/// longer refuses the resume. The store keeps the longest clean prefix,
/// drops the rest by appending one recovery marker (the log stays
/// insert-only; the rows stay for an auditor), and the plugin resumes
/// from the prefix, tells the user, and records the recovery in the
/// session's own log. Only a slice with no clean prefix at all refuses.
library;

import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_persistence/session_store_api.dart';
import 'package:tina_persistence/src/persistence_plugin.dart';
import 'package:tina_persistence/src/store_io.dart';

/// A raw connection, as an auditor would open one (the test seam the
/// store tests use).
Database sqlite3OpenForTest(String path) => sqlite3.open(path);

/// Two entries per turn, numbered from [from].
List<SessionEntry> entries(int from, [String text = 'x']) => [
      TurnStartedEntry(turnId: 't$from', at: 'a').withSeq(from),
      InputRecordedEntry(turnId: 't$from', text: '$text $from', at: 'a')
          .withSeq(from + 1),
    ];

/// The raw rows of the log table, as an auditor would read them.
List<Map<String, Object?>> rawRows(String path) {
  final db = sqlite3OpenForTest(path);
  try {
    return [
      for (final row in db.select('SELECT id, payload FROM log_registry ORDER BY id'))
        {
          'id': row['id'] as int,
          ...jsonDecode(row['payload'] as String) as Map<String, Object?>,
        },
    ];
  } finally {
    db.close();
  }
}

List<Map<String, Object?>> recoveryRows(String path, [String session = 's']) => [
      for (final row in rawRows(path))
        if (row['type'] == 'tina.recovery' && row['session_id'] == session) row,
    ];

/// A session whose first two entries are followed by a duplicate run of
/// them (what two writers leave), then more entries — live order
/// 0, 1, 0, 1, 2, 3; the clean prefix is the first two.
void duplicated(SessionStore store) {
  store.createSession('s', entries: entries(0));
  store.append('s', entries(0)); // the other writer's counter
  store.append('s', entries(2));
}

/// A session with one entry missing from the middle: 0, 1, 3, 4.
void gapped(SessionStore store) {
  store.createSession('s', entries: entries(0));
  store.append('s', entries(3));
}

late Directory tmp;
late String path;

/// Opens the store, lets [write] populate it, closes it: the run that
/// left the irregular slice behind.
void populated(void Function(SessionStore store) write) {
  final store = SessionStore.open(path);
  try {
    write(store);
  } finally {
    store.close();
  }
}

void main() {
  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('tina_slice_recovery_');
    path = '${tmp.path}/sessions.db';
  });
  tearDown(() => tmp.deleteSync(recursive: true));

  group('classifySeqRun', () {
    SliceCheck run(List<int> seqs) =>
        classifySeqRun([for (final s in seqs) (key: s * 10, seq: s)]);

    test('clean, gap, duplicate, and where the prefix ends', () {
      expect(run([0, 1, 2]).state, SliceState.clean);
      expect(run([0, 1, 2]).cleanRows, 3);
      expect(run([]).state, SliceState.clean);

      final gap = run([0, 1, 3, 4]);
      expect(gap.state, SliceState.gap);
      expect(gap.cleanRows, 2);
      expect(gap.irregularRowId, 30);
      expect(gap.afterRowId, 10);
      expect(gap.irregularSeq, 3);
      expect(gap.expectedSeq, 2);
      expect(gap.hasCleanPrefix, isTrue);
      expect('$gap', contains('gap at row 30'));

      final duplicate = run([0, 1, 1]);
      expect(duplicate.state, SliceState.duplicate);
      expect(duplicate.cleanRows, 2);
      final backwards = run([0, 1, 2, 1]);
      expect(backwards.state, SliceState.duplicate);
      expect(backwards.cleanRows, 3);
      expect('$duplicate', contains('duplicate at row 10'));
    });

    test('an irregular first row has no clean prefix', () {
      final first = run([5, 6]);
      expect(first.state, SliceState.gap);
      expect(first.cleanRows, 0);
      expect(first.afterRowId, isNull);
      expect(first.hasCleanPrefix, isFalse);
    });

    test('a missing seq reads as 0, as the stores always have', () {
      final check = classifySeqRun([(key: 1, seq: 0), (key: 2, seq: null)]);
      expect(check.state, SliceState.duplicate);
      expect(check.cleanRows, 1);
    });
  });

  group('the sqlite store', () {
    test('a duplicated slice recovers to its longest clean prefix, drops '
        'the rest, and keeps going', () {
      final store = SessionStore.open(path);
      addTearDown(store.close);
      duplicated(store);
      final original = store.readEntries('s');
      expect(original, hasLength(6), reason: 'two writers, two counters');

      final check = store.checkSlice('s');
      expect(check.state, SliceState.duplicate);
      expect(check.cleanRows, 2);

      final recovery = store.recoverSlice('s')!;
      expect(recovery.kind, SliceState.duplicate);
      expect(recovery.droppedRows, 4);
      expect(recovery.fromRowId, check.irregularRowId);
      expect(recovery.afterRowId, check.afterRowId);

      // The slice now reads clean, with the prefix only.
      expect(store.readEntries('s').map((e) => e.seq), [0, 1]);
      expect(store.checkSlice('s').state, SliceState.clean);
      expect(store.checkGaps('s'), isEmpty);
      expect(store.list().single.entries, 2);

      // One marker row, naming what it dropped; the rows themselves
      // stay in the file for an auditor.
      final marker = recoveryRows(path).single;
      expect(marker['dropped'], 4);
      expect(marker['kind'], 'duplicate');
      expect(marker['from_rowid'], recovery.fromRowId);
      expect(rawRows(path).where((r) => r['slice'] == 's'), hasLength(6));

      // New entries continue the prefix's run, after the marker.
      store.append('s', entries(2, 'after'));
      expect(store.readEntries('s').map((e) => e.seq), [0, 1, 2, 3]);
      expect(store.checkSlice('s').state, SliceState.clean);
      expect(store.list().single.entries, 4);

      // A second recovery is a no-op on a clean slice.
      expect(store.recoverSlice('s'), isNull);
      expect(recoveryRows(path), hasLength(1));
    });

    test('a gapped slice gets the same prefix recovery', () {
      final store = SessionStore.open(path);
      addTearDown(store.close);
      gapped(store);
      expect(store.checkSlice('s').state, SliceState.gap);

      final recovery = store.recoverSlice('s')!;

      expect(recovery.kind, SliceState.gap);
      expect(recovery.droppedRows, 2);
      expect(store.readEntries('s').map((e) => e.seq), [0, 1]);
      expect(store.checkGaps('s'), isEmpty);
      expect(recoveryRows(path).single['kind'], 'gap');
    });

    test('a recovery drops only its own session\'s rows', () {
      final store = SessionStore.open(path);
      addTearDown(store.close);
      store.createSession('parent', entries: entries(0, 'p'));
      store.createSession('child', entries: entries(0, 'c'));
      store.append('parent', entries(0, 'p again')); // the duplicate
      store.append('child', entries(2, 'c'));

      final recovery = store.recoverSlice('parent')!;

      expect(recovery.droppedRows, 2);
      expect(store.readEntries('parent').map((e) => e.seq), [0, 1]);
      expect(store.readEntries('child').map((e) => e.seq), [0, 1, 2, 3]);
      expect(store.checkSlice('child').state, SliceState.clean);
      expect(store.list().map((s) => (s.id, s.entries)),
          [('parent', 2), ('child', 4)]);
      // The recovery is the parent's latest activity, like a details
      // update.
      final parent = store.list().singleWhere((s) => s.id == 'parent');
      expect(parent.lastActivityKey, recoveryRows(path, 'parent').single['id']);
    });

    test('no clean prefix at all refuses, and changes nothing', () {
      final store = SessionStore.open(path);
      addTearDown(store.close);
      store.createSession('s', entries: entries(3));
      expect(store.checkSlice('s').hasCleanPrefix, isFalse);

      expect(
          () => store.recoverSlice('s'),
          throwsA(isA<SessionStoreException>().having((e) => e.message,
              'message', allOf(contains('corrupt beyond recovery'),
                  contains('no clean prefix'), contains('refusing')))));
      expect(recoveryRows(path), isEmpty);
      expect(store.readEntries('s'), hasLength(2), reason: 'untouched');
      expect(store.checkGaps('s'), hasLength(1));
    });

    test('recovery is one row: a reopen after it is consistent, and a '
        'reopen before it finds the irregularity intact and recovers then',
        () {
      // Crash BEFORE recovery: the next open sees the slice as it was
      // and recovers — never half-applied.
      populated(duplicated);
      final first = SessionStore.open(path);
      expect(first.checkSlice('s').state, SliceState.duplicate);
      final recovery = first.recoverSlice('s')!;
      first.close();

      // Crash AFTER recovery (nothing else written): the next open reads
      // the prefix, the marker, and nothing irregular.
      final second = SessionStore.open(path);
      addTearDown(second.close);
      expect(second.readEntries('s').map((e) => e.seq), [0, 1]);
      expect(second.checkSlice('s').state, SliceState.clean);
      expect(second.recoverSlice('s'), isNull);
      expect(recoveryRows(path).single['dropped'], recovery.droppedRows);
    });
  });

  group('through the persistence plugin', () {
    HostConfig config(_Recorder terminal) => HostConfig(
          providerFactory: (_) => _Scripted(),
          workingDirectory: tmp.path,
          plugins: [
            PersistencePlugin(
                openStore: () => SessionStore.open(path), terminal: terminal),
          ],
        );

    test('resuming a duplicated session keeps the prefix, says what it '
        'dropped, records the recovery, and continues the run', () async {
      populated(duplicated);
      final terminal = _Recorder();
      final host = Host.resume(config(terminal), 's');
      addTearDown(host.close);

      final from = recoveryRows(path).single['from_rowid'];
      expect(terminal.lines.single, allOf(
        contains('session s: recovered from duplicate sequence numbers'),
        contains('dropped 4 entries from row $from on'),
        contains('resumed from 2 clean entries'),
      ));
      // The loop was seeded with the prefix, and the record follows it.
      final seqs = host.session.loop.log.map((e) => e.seq).toList();
      expect(seqs.take(2), [0, 1]);
      final recovery = host.session.loop.log
          .whereType<PluginStateEntry>()
          .singleWhere((e) => e.pluginId == 'tina/persistence' && e.stateKey == 'recovery');
      expect(recovery.value!['kind'], 'slice_recovered');
      expect(recovery.value!['irregularity'], 'duplicate');
      expect(recovery.value!['dropped'], 4);
      expect(recovery.seq, 2, reason: 'the record continues the prefix run');
      // A turn after the resume continues the sequence; the store is
      // clean and the record is persisted where a later resume reads.
      await host.send('hello');
      final reader = SessionStore.open(path, readOnly: true);
      addTearDown(reader.close);
      final saved = reader.readEntries('s');
      expect(saved.map((e) => e.seq), List.generate(saved.length, (i) => i));
      expect(saved.whereType<PluginStateEntry>().map((e) => e.stateKey),
          contains('recovery'));
      expect(reader.checkSlice('s').state, SliceState.clean);
    });

    test('resuming a gapped session names the gap', () async {
      populated(gapped);
      final terminal = _Recorder();
      final host = Host.resume(config(terminal), 's');
      addTearDown(host.close);
      expect(terminal.lines.single, allOf(
        contains('recovered from a gap in the sequence'),
        contains('dropped 2 entries'),
        contains('resumed from 2 clean entries'),
      ));
    });

    test('a clean resume says nothing and records nothing', () {
      SessionStore.open(path)..createSession('s', entries: entries(0))..close();
      final terminal = _Recorder();
      final host = Host.resume(config(terminal), 's');
      addTearDown(host.close);
      expect(terminal.lines, isEmpty);
      expect(host.session.loop.log.whereType<PluginStateEntry>(), isEmpty);
      expect(recoveryRows(path), isEmpty);
    });

    test('a slice with no clean prefix refuses the resume, loudly', () {
      SessionStore.open(path)..createSession('s', entries: entries(3))..close();
      expect(
          () => Host.resume(config(_Recorder()), 's'),
          throwsA(isA<SessionStoreException>()
              .having((e) => e.message, 'message', contains('corrupt beyond recovery'))));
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
