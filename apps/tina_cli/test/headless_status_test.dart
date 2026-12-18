/// The live status file, through a real `tina run`: while the model is
/// being waited on the file already says so (phase, model, turn); a steer
/// written mid-run shows up as `steer_pending` without any session
/// change (the directory watch); at exit the same file carries the exit
/// facts beside the last view.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

Process? child;

void main() {
  test('headless: <store>.status is current while the run lives and final '
      'at exit', () async {
    final directory = Directory.systemTemp.createTempSync('tina-status-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      child?.kill(ProcessSignal.sigkill);
      await server.close(force: true);
      directory.deleteSync(recursive: true);
    });

    // Request 1 asks for a tool and parks until the test has read the
    // live status and written a steer. The call's guard is the next
    // boundary: the steer is read there, the call (not yet in flight)
    // is skipped, the steered turn is request 2, the judge is request 3.
    final release = Completer<void>();
    var requests = 0;
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      void delta(Object delta, String finish) => request.response.write(
          'data: ${jsonEncode({
                'choices': [
                  {'index': 0, 'delta': delta, 'finish_reason': finish},
                ],
              })}\n\n');
      switch (requests++) {
        case 0:
          await release.future;
          delta({
            'tool_calls': [
              {
                'index': 0,
                'id': 'call-1',
                'type': 'function',
                'function': {
                  'name': 'bash',
                  'arguments': jsonEncode({'command': 'echo hi'}),
                },
              },
            ],
          }, 'tool_calls');
        case 2:
          delta({'content': 'VERDICT: yes — it said PONG'}, 'stop');
        default:
          delta({'content': 'PONG'}, 'stop');
      }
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
''');
    final store = '${directory.path}/.tina/sessions.db';
    final status = File('$store.status');
    Future<Map<String, dynamic>?> readStatus() async {
      try {
        return jsonDecode(status.readAsStringSync()) as Map<String, dynamic>;
      } on FileSystemException {
        return null;
      } on FormatException {
        return null; // mid-rename; read again next poll
      }
    }

    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) throw StateError('no CLI root');
      root = root.parent;
    }
    final process = await Process.start(Platform.resolvedExecutable, [
      'run', 'bin/tina.dart', '--goal', 'say PONG',
      '--config', config.path,
      '--cwd', directory.path,
      '--store', store,
      '--no-sandbox',
      '--yolo',
    ], workingDirectory: root.path);
    child = process;
    final stderrText = StringBuffer();
    process.stderr.transform(utf8.decoder).listen(stderrText.write);

    // The first request parks: the run is thinking. Poll the file until
    // it says so (the process needs time to boot and send).
    // Cold start (build hooks, JIT) can take a while, far longer under a
    // loaded suite: three minutes of polling.
    Map<String, dynamic>? live;
    for (var i = 0; i < 1800; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      live = await readStatus();
      if (live?['phase'] == 'thinking') break;
    }
    expect(live, isNotNull, reason: 'stderr: $stderrText');
    expect(live!['phase'], 'thinking');
    expect(live['state'], 'running');
    expect(live['model'], 'local/stub');
    expect(live['turns'], 1);
    expect(live['steer_pending'], false);
    expect(live['exit_code'], isNull, reason: 'the run has not exited');
    expect(live['at'], isA<String>());

    // A steer arrives: no session change announces it, the directory
    // watch does — the flag flips in the file.
    File('$store.steer').writeAsStringSync('steer: then say PONG twice\n');
    Map<String, dynamic>? pending;
    for (var i = 0; i < 300; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      pending = await readStatus();
      if (pending?['steer_pending'] == true) break;
    }
    expect(pending?['steer_pending'], isTrue,
        reason: 'status: $pending stderr: $stderrText');

    release.complete();
    final code = await process.exitCode.timeout(const Duration(seconds: 60));
    expect(code, 0, reason: 'stderr: $stderrText');
    expect(File('$store.steer').existsSync(), isFalse, reason: 'consumed');

    final ended = (await readStatus())!;
    expect(ended['exit_code'], 0);
    expect(ended['state'], 'completed');
    expect(ended['stop_reason'], 'complete');
    expect(ended['phase'], 'idle');
    expect(ended['steer_pending'], false);
    expect(ended['turns'], 2, reason: 'the turn, then the steered turn');
    expect(ended['last_tool'], {
      'name': 'bash',
      'is_error': true,
    }, reason: 'skipped at its guard, so not executed');
    expect(ended['through_seq'], greaterThan(live['through_seq'] as int));
    expect(File('$store.status.tmp').existsSync(), isFalse);
  }, timeout: const Timeout(Duration(minutes: 4)));
}
