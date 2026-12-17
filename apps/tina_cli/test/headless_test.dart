import 'dart:convert';
import 'dart:io';
import 'dart:async';
import 'package:test/test.dart';
import 'package:tina/tina.dart';
import 'package:tina/session.dart';
import 'package:tina/tui.dart';
import 'package:tina/src/run_status.dart';
import 'package:tina_persistence/tina_persistence.dart';
import 'package:tina_goals/tina_goals.dart';
import 'package:tina_tools/tina_tools.dart';

void main() {
  test(
    'SIGINT cancels a headless goal while its judge stream is waiting',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'tina-headless-signal-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final judging = Completer<void>();
      final config = File('${directory.path}/config')
        ..writeAsStringSync('''
[default]
provider = "local"
model = "goal"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["goal"]
[plugins]
enabled = ["tina/goals"]
''');
      Process? child;
      addTearDown(() async {
        child?.kill(ProcessSignal.sigkill);
        await server.close(force: true);
        directory.deleteSync(recursive: true);
      });
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        final isJudge = (body['messages'] as List).any(
          (message) =>
              message['role'] == 'system' &&
              message['content'].toString().contains('You judge whether'),
        );
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
        );
        if (isJudge) {
          request.response.write(': waiting\n\n');
          await request.response.flush();
          judging.complete();
          return; // Leave the HTTP stream open until the client cancels.
        }
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'work complete'},
                'finish_reason': 'stop',
              },
            ],
          })}\n\ndata: [DONE]\n\n',
        );
        await request.response.close();
      });
      child = await Process.start(Platform.resolvedExecutable, [
        'run',
        'bin/tina.dart',
        '--config',
        config.path,
        '--cwd',
        directory.path,
        '--no-sandbox',
        '--goal',
        'finish',
      ]);
      final output = child.stdout.transform(utf8.decoder).join();
      final errors = child.stderr.transform(utf8.decoder).join();
      await child.stdin.close();
      // A cold source launch builds its native assets before contacting the
      // fixture server. The cancellation deadline begins only after it is ready.
      await judging.future.timeout(const Duration(minutes: 2));
      expect(child.kill(ProcessSignal.sigint), isTrue);
      expect(
        await child.exitCode.timeout(const Duration(seconds: 10)),
        130,
        reason: await errors,
      );
      expect(await output, contains('work complete'));
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'headless goal, model override, continue and unattended approvals',
    () async {
      final directory = Directory.systemTemp.createTempSync('tina-headless-');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
        directory.deleteSync(recursive: true);
      });
      final requests = <Map<String, dynamic>>[];
      final credentials = <String?>[];
      final config = File('${directory.path}/config')
        ..writeAsStringSync('''
[default]
provider = "local"
model = "first"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["first", "second"]
[providers.another]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "another-fixture"
models = ["remote"]
[plugins]
enabled = ["tina/persistence", "tina/session-controls", "tina/goals"]
''');
      var tools = false;
      var fail = false;
      var verdict = 'VERDICT: yes — completed';
      server.listen((request) async {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>;
        final judging = (body['tools'] as List?)?.isNotEmpty != true;
        if (!judging) {
          requests.add(body);
          credentials.add(request.headers.value('authorization'));
        }
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        if (fail) {
          await request.response.close();
          return;
        }
        final toolCall = tools && !judging;
        final delta = judging
            ? {'content': verdict}
            : toolCall
            ? {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'write-1',
                    'type': 'function',
                    'function': {
                      'name': 'write',
                      'arguments': jsonEncode({
                        'path': '${directory.path}/should-not-exist',
                        'content': 'denied',
                      }),
                    },
                  },
                ],
              }
            : {'content': 'headless answer'};
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {'index': 0, 'delta': delta, 'finish_reason': toolCall ? 'tool_calls' : 'stop'},
            ],
          })}\n\n',
        );
        request.response.write('data: [DONE]\n\n');
        if (!judging) tools = false;
        await request.response.close();
      });
      final args = ['--config', config.path, '--cwd', directory.path];
      bool isGoalContext(Map message) =>
          (message['content'] as String).startsWith('<session-context source="tina/goals">');
      Object? lastUserPrompt() => (requests.last['messages'] as List)
          .cast<Map>().lastWhere((message) => message['role'] == 'user' &&
              !isGoalContext(message))['content'];
      expect(
        await runCli([...args, '--goal', 'hello', '--model', 'second']),
        0,
      );
      expect(requests.single['model'], 'second');
      expect(await runCli([...args, '--continue', '--goal', 'next']), 0);
      expect(requests.last['model'], 'second');
      final resumed = (requests.last['messages'] as List)
          .cast<Map>().where((message) => message['role'] != 'system').toList();
      final sections = resumed.where(isGoalContext);
      expect(sections.map((message) => message['content']),
          [contains('Goal: hello'), contains('Goal: next')]);
      expect(resumed.where((message) => !isGoalContext(message))
          .map((message) => message['content']), ['hello', 'headless answer', 'next']);
      expect(
        await runCli([
          ...args,
          '--goal',
          'cross provider',
          '--model',
          'another/remote',
        ]),
        0,
      );
      expect(requests.last['model'], 'remote');
      expect(credentials.last, 'Bearer another-fixture');
      expect(await runCli([...args, '--continue', '--goal', 'restored']), 0);
      expect(requests.last['model'], 'remote');
      expect(credentials.last, 'Bearer another-fixture');
      tools = true;
      verdict = 'VERDICT: unclear — requested write was denied';
      // A genuine verdict that did not verify the goal: 70, not a bare 1.
      expect(
        await runCli([
          ...args,
          '--goal',
          'write a file',
        ]).timeout(const Duration(seconds: 10)),
        70,
      );
      expect(File('${directory.path}/should-not-exist').existsSync(), false);
      final messages = requests.last['messages'] as List;
      expect(messages.any((m) => m['role'] == 'tool'), true);
      verdict = 'VERDICT: yes — completed';
      var root = Directory.current;
      while (!File('${root.path}/bin/tina.dart').existsSync()) {
        if (root.parent.path == root.path) {
          throw StateError('Cannot locate the CLI application');
        }
        root = root.parent;
      }
      final child = await Process.start(Platform.resolvedExecutable, [
        'run',
        'bin/tina.dart',
        ...args,
        '--no-sandbox',
        '--goal',
        '-',
      ], workingDirectory: root.path);
      addTearDown(() => child.kill(ProcessSignal.sigkill));
      final output = child.stdout.transform(utf8.decoder).join();
      final errors = child.stderr.transform(utf8.decoder).join();
      child.stdin.writeln('piped goal');
      await child.stdin.close();
      expect(
        // This source subprocess includes native asset compilation at
        // startup: about 60 s cold on an idle 4-core host (14 s warm), and
        // over two minutes on a shared CI runner under `dart test -j 4`
        // (PR #112's run 48088470548 timed out at exactly 2:00 here, on a
        // Dart tree identical to the previous green run). Five minutes
        // bounds the cold case under load; the warm case is unchanged.
        await child.exitCode.timeout(const Duration(minutes: 5)),
        0,
        reason: await errors,
      );
      expect(await output, contains('headless answer'));
      expect(await errors, isNot(contains('provider error')));
      expect(
        (requests.last['messages'] as List).first['content'],
        contains('OS sandbox deliberately disabled'),
      );
      expect(lastUserPrompt(), 'piped goal\n');

      // `--goal @FILE` is sugar over `-`: the same text, no pipe to hold.
      // An unreadable file and a file that is not a goal are usage errors.
      final goalFile = File('${directory.path}/goal.txt')
        ..writeAsStringSync('file goal\n');
      expect(await runCli([...args, '--goal', '@${goalFile.path}']), 0);
      expect(lastUserPrompt(), 'file goal\n');
      goalFile.writeAsStringSync('x' * (goalMaxTextLength + 1));
      expect(await runCli([...args, '--goal', '@${goalFile.path}']), 64);
      expect(
        await runCli([...args, '--goal', '@${directory.path}/missing.txt']),
        64,
      );
      // A goal that starts with @ is written with the @ doubled (review S2).
      expect(
        await runCli([...args, '--goal', "@@alice's PR: fix the flaky test"]),
        0,
      );
      expect(lastUserPrompt(), "@alice's PR: fix the flaky test");

      // Validate stdin after reading it, before opening a session or contacting
      // the provider. The literal '-' must never become the objective.
      // The process above covers the real stdin adapter; invalid inputs use the
      // same entry point without paying for another cold Dart startup each.
      for (final invalid in ['   ', 'x' * (goalMaxTextLength + 1)]) {
        final count = requests.length;
        expect(
          await runCli([
            ...args,
            '--goal',
            '-',
          ], readStdin: () async => invalid),
          64,
        );
        expect(requests, hasLength(count));
      }
      fail = true;
      // The provider died mid-work: 69 EX_UNAVAILABLE, nothing was judged.
      expect(await runCli([...args, '--goal', 'fail']), 69);
      expect(await runCli([...args, '--goal', '   ']), 64);
      expect(await runCli([...args, '--models', 'local']), 0);
      final store = SessionStore.open(defaultSessionStorePath(directory.path));
      try {
        expect(store.list().any((s) => s.model == 'local/second'), true);
      } finally {
        store.close();
      }
    },
    // Leave room around the source child's startup deadline on shared CI hosts.
    timeout: const Timeout(Duration(minutes: 6)),
  );
  test(
    'headless goals wait for verdicts and honor explicit turn bounds',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'tina-headless-goal-',
      );
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await server.close(force: true);
        directory.deleteSync(recursive: true);
      });
      final config = File('${directory.path}/config')
        ..writeAsStringSync('''
[default]
provider = "local"
model = "goal"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["goal"]
[plugins]
enabled = ["tina/goals"]
''');
      var turns = 0, judgments = 0;
      var invalidJudge = false;
      server.listen((request) async {
        final body =
            jsonDecode(await utf8.decoder.bind(request).join())
                as Map<String, dynamic>;
        final judging = (body['tools'] as List?)?.isNotEmpty != true;
        if (judging) {
          judgments++;
        } else {
          turns++;
        }
        final text = !judging
            ? 'goal work'
            : invalidJudge
            ? 'invalid verdict'
            : judgments.isEven
            ? 'VERDICT: yes — completed'
            : 'VERDICT: no — work remains';
        request.response.headers.contentType = ContentType(
          'text',
          'event-stream',
          charset: 'utf-8',
        );
        request.response.write(
          'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': text},
                'finish_reason': 'stop',
              },
            ],
          })}\n\n',
        );
        request.response.write('data: [DONE]\n\n');
        await request.response.close();
      });
      final args = ['--config', config.path, '--cwd', directory.path];
      // The run's end is on disk, not only in the exit code: <store>.status.
      final status = File(runStatusPath(
          storePath: null, workingDirectory: directory.path));
      Map<String, Object?> readStatus() =>
          jsonDecode(status.readAsStringSync()) as Map<String, Object?>;
      expect(
        await runCli([
          ...args,
          '--goal',
          'Finish the work',
          '--max-goal-turns',
          '2',
        ]),
        0,
      );
      expect(turns, 2);
      expect(judgments, 2);
      expect(readStatus()['exit_code'], 0);
      expect(readStatus()['state'], 'completed');
      expect(readStatus()['stop_reason'], 'complete');
      expect(readStatus()['reason'], isNull);
      expect(readStatus()['detail'], '');
      expect(readStatus()['turns'], 2);
      expect(readStatus()['session'], isNotEmpty);
      turns = 0;
      judgments = 0;
      // Bound reached while the judge still reported progress: 70. The
      // hook sees the same end in its environment.
      final hook = File('${directory.path}/on-exit.txt');
      expect(
        await runCli([
          ...args,
          '--goal',
          'Finish the work',
          '--max-goal-turns',
          '1',
          '--on-exit',
          'printf "%s %s %s" "\$TINA_EXIT_CODE" "\$TINA_REASON" "\$TINA_SESSION" > "${hook.path}"',
        ]),
        70,
      );
      expect(turns, 1);
      expect(judgments, 1);
      expect(readStatus()['exit_code'], 70);
      expect(readStatus()['state'], 'failed');
      expect(readStatus()['stop_reason'], 'error');
      expect(readStatus()['reason'], 'goal/max-turns');
      expect(readStatus()['detail'], contains('turn bound (1)'));
      expect(readStatus()['turns'], 1);
      expect(
        hook.readAsStringSync(),
        '70 goal/max-turns ${readStatus()['session']}',
      );
      invalidJudge = true;
      turns = 0;
      judgments = 0;
      // Nothing was judged: 75 EX_TEMPFAIL, worth a retry.
      expect(await runCli([...args, '--goal', 'Finish the work']), 75);
      expect(turns, 1);
      expect(judgments, 1);
      expect(readStatus()['exit_code'], 75);
      expect(readStatus()['reason'], 'goal/judge-failed');
      // A usage error starts no run: the previous status stays as it was.
      expect(
        await runCli([...args, '--goal', 'Work', '--max-goal-turns', '0']),
        64,
      );
      expect(await runCli([...args, '--max-goal-turns', '2']), 64);
      expect(await runCli([...args, '--on-exit', 'true']), 64);
      expect(readStatus()['exit_code'], 75);
      config.writeAsStringSync(
        config.readAsStringSync().replaceFirst(
          'enabled = ["tina/goals"]',
          'enabled = []',
        ),
      );
      final requestsBefore = turns + judgments;
      expect(await runCli([...args, '--goal', 'Work']), 78);
      expect(turns + judgments, requestsBefore);
    },
  );

  test('a goal that fails validation is one line on both streams, no help dump',
      () async {
    final directory =
        Directory.systemTemp.createTempSync('tina-headless-usage-');
    addTearDown(() => directory.deleteSync(recursive: true));
    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Cannot locate the CLI application');
      }
      root = root.parent;
    }
    final child = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/tina.dart',
      '--cwd',
      directory.path,
      '--goal',
      'x' * (goalMaxTextLength + 1),
    ], workingDirectory: root.path);
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    expect(
      await child.exitCode.timeout(const Duration(minutes: 5)),
      64,
      reason: await errors,
    );
    // The reason, once, on the stream a harness keeps as well as the one a
    // human watches — and not the whole help after it.
    const line =
        'tina: --goal must be 1–$goalMaxTextLength characters (see --help)';
    expect((await output).trim(), line);
    expect(await errors, contains(line));
    expect(await errors, isNot(contains('usage: tina')));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('without a sandbox backend the one-time warning reaches stderr once',
      () async {
    final directory =
        Directory.systemTemp.createTempSync('tina-headless-sandbox-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      server.close(force: true);
      directory.deleteSync(recursive: true);
    });
    // The production probe decides which branch this host exercises: no
    // backend (a container without bwrap) or a real one (CI installs it).
    final probe = OsSandboxRunner(
        inner: const IoProcessRunner(),
        plan: SandboxPlan(workspaceRoot: directory.path));
    final passThrough = probe.backend == SandboxBackend.passThrough;
    final config = File('${directory.path}/config')
      ..writeAsStringSync('''
[default]
provider = "local"
model = "goal"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["goal"]
[plugins]
enabled = ["tina/goals"]
''');
    var toolCalls = 0;
    server.listen((request) async {
      final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
      final judging = (body['tools'] as List?)?.isNotEmpty != true;
      final call = !judging && toolCalls++ == 0;
      request.response.headers.contentType = ContentType('text', 'event-stream',
          charset: 'utf-8');
      final delta = judging
          ? {'content': 'VERDICT: yes — the command ran'}
          : call
              ? {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'run-1',
                      'type': 'function',
                      'function': {
                        'name': 'bash',
                        'arguments': jsonEncode({'command': 'echo hi'}),
                      },
                    },
                  ],
                }
              : {'content': 'ran it'};
      request.response.write(
        'data: ${jsonEncode({
          'choices': [
            {
              'index': 0,
              'delta': delta,
              'finish_reason': call ? 'tool_calls' : 'stop',
            },
          ],
        })}\n\n',
      );
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });
    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Cannot locate the CLI application');
      }
      root = root.parent;
    }
    final child = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/tina.dart',
      '--config',
      config.path,
      '--cwd',
      directory.path,
      '--yolo',
      '--goal',
      'run a command',
    ], workingDirectory: root.path);
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    expect(
      await child.exitCode.timeout(const Duration(minutes: 5)),
      0,
      reason: await errors,
    );
    expect(await output, contains('ran it'));
    final text = await errors;
    if (passThrough) {
      // Once per run, as a session notice on stderr — for the harness —
      // not only inside the first command's captured output, for the model.
      expect('tina: OS sandbox unavailable ('.allMatches(text), hasLength(1));
      expect(
        text,
        contains('tina: OS sandbox unavailable (${probe.passThroughReason})'),
      );
    } else {
      expect(text, isNot(contains('OS sandbox unavailable')));
    }
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('--on-exit cannot hold the process open past its limit', () async {
    final directory = Directory.systemTemp.createTempSync('tina-headless-hook-');
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      server.close(force: true);
      directory.deleteSync(recursive: true);
    });
    server.listen((request) async {
      await utf8.decoder.bind(request).join();
      request.response.headers.contentType =
          ContentType('text', 'event-stream', charset: 'utf-8');
      request.response.write(
        'data: ${jsonEncode({
          'choices': [
            {
              'index': 0,
              'delta': {'content': 'VERDICT: yes — done'},
              'finish_reason': 'stop',
            },
          ],
        })}\n\n',
      );
      request.response.write('data: [DONE]\n\n');
      await request.response.close();
    });
    final config = File('${directory.path}/config')
      ..writeAsStringSync('''
[default]
provider = "local"
model = "goal"
[providers.local]
base_url = "http://127.0.0.1:${server.port}/v1"
api_key = "fixture"
models = ["goal"]
[plugins]
enabled = ["tina/goals"]
''');
    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Cannot locate the CLI application');
      }
      root = root.parent;
    }
    final status = File(
        runStatusPath(storePath: null, workingDirectory: directory.path));
    final child = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/tina.dart',
      '--config',
      config.path,
      '--cwd',
      directory.path,
      '--goal',
      'finish',
      '--on-exit',
      'printf "hook started\\n"; sleep 8',
    ], workingDirectory: root.path);
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    final code = await child.exitCode.timeout(const Duration(minutes: 5));
    final exitAt = DateTime.now();
    expect(code, 0, reason: await errors);
    // The hook prints, then sleeps past the 5 s limit. Measured from the
    // status file — written the moment the hook starts — to the process
    // exit: within the limit plus noise. Before the fix the VM waited for
    // the child (the limit only bounded this function, not the process).
    final elapsed = exitAt.difference(status.lastModifiedSync());
    // (Without the explicit exit this measured 8 154 ms: the child's life.)
    expect(elapsed, lessThan(const Duration(seconds: 6)),
        reason: 'exit ${elapsed.inMilliseconds} ms after the status file');
    // What the hook printed before the limit is on stderr already; stdout
    // stays the run's own.
    expect(await errors,
        allOf(contains('hook started'), contains('still running after 5 s')));
    expect(await output, isNot(contains('hook started')));
  }, timeout: const Timeout(Duration(minutes: 6)));

  test('a usage error under --pipes leaves stdout to the protocol', () async {
    final directory =
        Directory.systemTemp.createTempSync('tina-headless-pipes-usage-');
    addTearDown(() => directory.deleteSync(recursive: true));
    var root = Directory.current;
    while (!File('${root.path}/bin/tina.dart').existsSync()) {
      if (root.parent.path == root.path) {
        throw StateError('Cannot locate the CLI application');
      }
      root = root.parent;
    }
    final child = await Process.start(Platform.resolvedExecutable, [
      'run',
      'bin/tina.dart',
      '--cwd',
      directory.path,
      '--pipes',
      '--backend',
      'nope',
    ], workingDirectory: root.path);
    addTearDown(() => child.kill(ProcessSignal.sigkill));
    final output = child.stdout.transform(utf8.decoder).join();
    final errors = child.stderr.transform(utf8.decoder).join();
    expect(
      await child.exitCode.timeout(const Duration(minutes: 5)),
      64,
      reason: await errors,
    );
    // stdout under --pipes is one JSON object per line for the launcher;
    // the one-line reason would not parse, so it stays on stderr only.
    expect(await output, isEmpty);
    expect(
      await errors,
      contains('tina: --backend must be auto, ansi, notcurses (see --help)'),
    );
  }, timeout: const Timeout(Duration(minutes: 6)));
}
