/// The `events` op over real pipes: the headless event projection is a
/// filtered view of the log with the log's own sequence numbers — a
/// consumer subscribes, receives live `event`s beside the `entry`s, pages
/// the backlog after a disconnect by `nextAfterSeq`, and never misses or
/// double-reads an event. Existing consumers are untouched: without the
/// op, no `event` is emitted at all.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

Process? child;

void main() {
  test('pipes: events op pages the projection, streams it live, resumes '
      'by seq without repeats', () async {
    final directory = Directory.systemTemp.createTempSync('tina-pipes-ev-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      child?.kill(ProcessSignal.sigkill);
      await server.close(force: true);
      directory.deleteSync(recursive: true);
    });

    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType = ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write('data: ${jsonEncode({
            'choices': [
              {'index': 0, 'delta': {'content': 'PONG'}, 'finish_reason': 'stop'},
            ],
          })}\n\n');
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });

    final config = File('${directory.path}/config')
      ..writeAsStringSync('''
[default]
provider = "local"
model = "stub"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["stub"]
[plugins]
enabled = ["tina/persistence"]
''');

    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) throw StateError('no CLI root');
      root = root.parent;
    }
    final process = await Process.start(Platform.resolvedExecutable, [
      'run', 'bin/tina.dart',
      '--config', config.path,
      '--cwd', directory.path,
      '--no-sandbox',
      '--yolo',
      '--pipes',
    ], workingDirectory: root.path);
    child = process;
    final transcript = <String>[];
    final stderrText = StringBuffer();
    process.stderr.transform(utf8.decoder).listen(stderrText.write);
    final events = <Map<String, dynamic>>[];
    final waiters = <bool Function(Map<String, dynamic>), Completer<Map<String, dynamic>>>{};
    process.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen((line) {
      transcript.add(line);
      final event = jsonDecode(line) as Map<String, dynamic>;
      events.add(event);
      for (final entry in waiters.entries.toList()) {
        if (entry.key(event) && !entry.value.isCompleted) entry.value.complete(event);
      }
    });

    Future<Map<String, dynamic>> waitFor(String what, bool Function(Map<String, dynamic>) predicate,
        {Duration timeout = const Duration(seconds: 90)}) {
      final seen = events.where(predicate).firstOrNull;
      if (seen != null) return Future.value(seen);
      final completer = Completer<Map<String, dynamic>>();
      waiters[predicate] = completer;
      return completer.future.timeout(timeout, onTimeout: () {
        throw StateError('timed out waiting for $what; events so far:\n'
            '${transcript.take(80).join('\n')}\nstderr: $stderrText');
      });
    }

    void send(Map<String, dynamic> request) => process.stdin.writeln(jsonEncode(request));
    Map<String, dynamic> page(String id) => events.lastWhere((e) =>
        e['type'] == 'events-page' && e['for'] == id);
    int settled = 0;
    Future<void> turn(String id) async {
      send({'op': 'submit', 'id': id, 'line': 'say PONG'});
      await waitFor('$id completed', (e) => e['type'] == 'receipt' && e['id'] == id && e['state'] == 'completed');
      settled++;
      // The receipt can precede the observation loop's last entries by a
      // tick; the turn_ended entry is the durable end.
      await waitFor('turn_ended entry $settled', (e) =>
          e['type'] == 'entry' && e['entry']['type'] == 'turn_ended' &&
          (e['entry']['reason'] == 'complete') &&
          events.where((x) => x['type'] == 'entry' && x['entry']['type'] == 'turn_ended').length >= settled);
    }

    // Cold start under a loaded suite: the pipes suite's own comment
    // allows "over two minutes on a shared CI runner"; this gives three.
    await waitFor('ready', (e) => e['type'] == 'ready',
        timeout: const Duration(minutes: 3));

    // Before the op: no projected events are emitted at all.
    send({'op': 'status'});
    await waitFor('status', (e) => e['type'] == 'status');
    expect(events.where((e) => e['type'] == 'event'), isEmpty);

    // Subscribe filtered, on an empty log: an empty page, live on.
    send({'op': 'events', 'id': 'e0', 'afterSeq': -1, 'kinds': ['turn_started', 'turn_ended']});
    final e0 = await waitFor('e0 page', (e) => e['type'] == 'events-page' && e['for'] == 'e0');
    expect(e0['events'], isEmpty);
    expect(e0['live'], isTrue);
    expect(e0['kinds'], unorderedEquals(['turn_started', 'turn_ended']));

    await turn('c1');
    // Live: exactly the admitted kinds, each on a real entry's seq.
    final live = events.where((e) => e['type'] == 'event').toList();
    expect(live.map((e) => e['event']['kind']), ['turn_started', 'turn_ended']);
    final entrySeqs = {for (final e in events) if (e['type'] == 'entry') e['seq']};
    expect(live.map((e) => e['event']['seq']), everyElement(isIn(entrySeqs)));
    expect(live.first['event']['model'], 'local/stub');

    // The backlog, every kind, from the beginning.
    send({'op': 'events', 'id': 'e1', 'afterSeq': -1});
    await waitFor('e1 page', (e) => e['type'] == 'events-page' && e['for'] == 'e1');
    final e1 = page('e1');
    final kinds = [for (final e in e1['events'] as List) e['kind']];
    expect(kinds, containsAll(['turn_started', 'input', 'reply', 'turn_ended']));
    final seqs = [for (final e in e1['events'] as List) e['seq'] as int];
    expect(seqs, [...seqs]..sort(), reason: 'log order');
    expect(e1['nextAfterSeq'], seqs.last);
    expect(e1['hasMore'], isFalse);

    // Resuming from the page's cursor: nothing new, nothing twice.
    final cursor = e1['nextAfterSeq'] as int;
    send({'op': 'events', 'id': 'e2', 'afterSeq': cursor});
    await waitFor('e2 page', (e) => e['type'] == 'events-page' && e['for'] == 'e2');
    expect(page('e2')['events'], isEmpty);
    expect(page('e2')['nextAfterSeq'], cursor);

    // A second turn, then the same cursor: exactly its events.
    await turn('c2');
    send({'op': 'events', 'id': 'e3', 'afterSeq': cursor});
    await waitFor('e3 page', (e) => e['type'] == 'events-page' && e['for'] == 'e3');
    final e3 = page('e3');
    final resumed = [for (final e in e3['events'] as List) e as Map<String, dynamic>];
    expect(resumed.map((e) => e['kind']), containsAll(['turn_started', 'input', 'reply', 'turn_ended']));
    expect(resumed.map((e) => e['seq'] as int), everyElement(greaterThan(cursor)));
    final firstTurn = resumed.firstWhere((e) => e['kind'] == 'turn_started')['turn'];
    expect(firstTurn, isNot(live.first['event']['turn']));

    // An unknown kind is refused by name, with the vocabulary.
    send({'op': 'events', 'id': 'e4', 'kinds': ['nope']});
    final refused = await waitFor('e4 refused', (e) => e['type'] == 'error' && '${e['op']}' == 'events');
    expect(refused['error'], contains('unknown event kind: nope'));

    send({'op': 'shutdown'});
    await waitFor('bye', (e) => e['type'] == 'bye');
  }, timeout: const Timeout(Duration(minutes: 8)));
}
