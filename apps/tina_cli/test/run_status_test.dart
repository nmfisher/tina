import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import 'package:tina/src/run_status.dart';

const _bound = RunStatus(
    session: 'sess-1',
    exitCode: 70,
    state: 'failed',
    stopReason: 'error',
    reason: 'goal/max-turns',
    detail: 'The turn bound (2) was reached.',
    turns: 2);

void main() {
  late Directory directory;
  setUp(() => directory = Directory.systemTemp.createTempSync('tina_run_status_'));
  tearDown(() => directory.deleteSync(recursive: true));

  test('the status path is the store path, suffixed', () {
    expect(runStatusPath(storePath: '/x/sessions.db', workingDirectory: '/w'),
        '/x/sessions.db.status');
    expect(runStatusPath(storePath: null, workingDirectory: '/w'),
        '/w/.tina/sessions.db.status');
  });

  test('a status is written whole, replaces the previous one, leaves no temp',
      () async {
    final path = '${directory.path}/nested/run.status';
    await writeRunStatus(path, _bound);
    final decoded =
        jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
    expect(decoded['session'], 'sess-1');
    expect(decoded['exit_code'], 70);
    expect(decoded['state'], 'failed');
    expect(decoded['stop_reason'], 'error');
    expect(decoded['reason'], 'goal/max-turns');
    expect(decoded['detail'], 'The turn bound (2) was reached.');
    expect(decoded['turns'], 2);
    expect(DateTime.parse(decoded['at'] as String).isUtc, isTrue);
    await writeRunStatus(
        path,
        const RunStatus(
            session: 'sess-2', exitCode: 0, state: 'completed', turns: 1));
    final replaced =
        jsonDecode(File(path).readAsStringSync()) as Map<String, Object?>;
    expect(replaced['session'], 'sess-2');
    expect(replaced['reason'], isNull);
    expect(replaced['detail'], '');
    expect(File('$path.tmp').existsSync(), isFalse,
        reason: 'the temp is renamed away, never left beside the target');
  });

  test('why prefers the typed reason, then the stop reason, then the state',
      () {
    expect(_bound.why, 'goal/max-turns');
    expect(
        const RunStatus(
                session: 's', exitCode: 1, state: 'failed', stopReason: 'error',
                turns: 1)
            .why,
        'error');
    expect(
        const RunStatus(session: 's', exitCode: 78, state: 'rejected', turns: 0)
            .why,
        'rejected');
  });

  test('clearing removes the previous status and tolerates none', () {
    final path = '${directory.path}/run.status';
    clearRunStatus(path);
    File(path).writeAsStringSync('{}');
    clearRunStatus(path);
    expect(File(path).existsSync(), isFalse);
  });

  test('the hook sees the run in its environment; a failing one is not fatal',
      () async {
    final out = '${directory.path}/hook.out';
    await runOnExitHook(
        'printf "%s|%s|%s|%s" "\$TINA_EXIT_CODE" "\$TINA_REASON" '
        '"\$TINA_SESSION" "\$TINA_STATUS" > "${directory.path}/hook.out"',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path);
    expect(File(out).readAsStringSync(),
        '70|goal/max-turns|sess-1|${directory.path}/run.status');
    await runOnExitHook('exit 3',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path);
  });

  test('a hook that does not finish is left running after the limit', () async {
    final watch = Stopwatch()..start();
    await runOnExitHook(
        'sleep 8',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path,
        limit: const Duration(milliseconds: 300));
    expect(watch.elapsed, lessThan(const Duration(seconds: 5)),
        reason: 'the exit is never held open by the hook');
  });

  test('a quick hook returns at once, not when the limit expires', () async {
    final watch = Stopwatch()..start();
    await runOnExitHook('true',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path,
        limit: const Duration(seconds: 30));
    expect(watch.elapsed, lessThan(const Duration(seconds: 10)));
  });

  test("a quick hook's last lines are read to the end after its exit", () async {
    // 200 000 lines as fast as the pipe takes them, then exit: the exit
    // can be reported before the pipes have drained, and what was still
    // in flight used to be dropped with the cancel.
    final bytes = <int>[];
    await runOnExitHook('seq 1 200000',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path,
        output: bytes.addAll);
    final lines = const LineSplitter().convert(utf8.decode(bytes));
    expect(lines, hasLength(200000));
    expect(lines.last, '200000');
  });

  test('output still in flight after the hook exits is read, within the limit',
      () async {
    final bytes = <int>[];
    final watch = Stopwatch()..start();
    // The hook exits at once; a child it left behind writes to its
    // stderr half a second later, keeping the pipe open until then.
    await runOnExitHook('(sleep 0.5; echo late >&2) & echo done',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path,
        output: bytes.addAll);
    final text = utf8.decode(bytes);
    expect(text, contains('done\n'));
    expect(text, contains('late\n'),
        reason: 'read to the end of the pipe, not to the exit');
    expect(watch.elapsed, greaterThanOrEqualTo(const Duration(milliseconds: 400)));
  });

  test('that drain is bounded by what remains of the limit', () async {
    final bytes = <int>[];
    final watch = Stopwatch()..start();
    // The child holds stderr for far longer than the limit: the drain
    // stops at the limit, and the hook's side is left to its own devices.
    await runOnExitHook('(sleep 20; echo late >&2) & echo done',
        status: _bound,
        statusPath: '${directory.path}/run.status',
        workingDirectory: directory.path,
        limit: const Duration(milliseconds: 400),
        output: bytes.addAll);
    expect(utf8.decode(bytes), 'done\n');
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)),
        reason: 'the exit is never held open by the hook');
  });

  test('finishing writes the status and runs the hook, in that order',
      () async {
    final path = '${directory.path}/run.status';
    final seen = '${directory.path}/seen';
    await finishRun(
        statusPath: path,
        status: _bound,
        onExit:
            'test -f "\$TINA_STATUS" && printf yes > "${directory.path}/seen"',
        workingDirectory: directory.path);
    expect(File(seen).readAsStringSync(), 'yes',
        reason: 'the hook can read the status file of the run it reports');
    expect(File(path).existsSync(), isTrue);
    // No hook asked for: nothing runs, the status is still there.
    await finishRun(
        statusPath: path, status: _bound, workingDirectory: directory.path);
    expect(File(path).existsSync(), isTrue);
  });
}
