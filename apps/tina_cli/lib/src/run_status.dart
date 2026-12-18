/// How a headless run's end is made observable without polling a process:
/// a status file next to the session store, and an optional `--on-exit`
/// hook told the same thing through its environment. Both are the CLI's.
///
/// The file exists from the moment the run starts: while the run lives it
/// carries the live view (run_status_view.dart — phase, model, spend, last
/// tool, last error, steer pending; `state` is `running` or `idle`, and
/// there is no `exit_code`), rewritten on change and never per tick; the
/// record that carries `exit_code` is the run's end, written once after
/// the last output line and never overwritten — a harness that reads
/// `exit_code` has the whole run behind it. Nothing here touches the
/// session log, which stays the record of *what happened*; this is the
/// record of *how the run is going, and how it ended*.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tina_engine_2/tina_engine_2.dart';

import 'assembly.dart';

/// `<store>.status`: the store path a harness already knows, suffixed, so
/// the default lands in `<cwd>/.tina/sessions.db.status`.
String runStatusPath({
  required String? storePath,
  required String workingDirectory,
}) =>
    '${storePath ?? defaultSessionStorePath(workingDirectory)}.status';

/// Removes a previous run's status before a new run starts, so a harness
/// never reads the last run's end as this one's. Best effort: a status
/// that cannot be removed is reported and left in place.
void clearRunStatus(String path) {
  try {
    final file = File(path);
    if (file.existsSync()) file.deleteSync();
  } on FileSystemException catch (e) {
    stderr.writeln('tina: cannot remove the previous run status $path '
        '(${e.osError?.message ?? e.message})');
  }
}

/// The turns a session log records ([RunStatus.turns]).
int turnsIn(Iterable<SessionEntry> log) =>
    log.whereType<TurnEndedEntry>().length;

/// The end of one headless command run, as the status file and the hook's
/// environment both carry it — the record with `exit_code`, beside the
/// run's last live view.
final class RunStatus {
  const RunStatus({
    required this.session,
    required this.exitCode,
    required this.state,
    this.stopReason,
    this.reason,
    this.detail = '',
    required this.turns,
    this.view,
  });

  /// The live view of the run (run_status_view.dart, `LiveRunStatus.toMap`)
  /// as it stood at exit: phase, model, spend, last tool, last error —
  /// the same fields the file carried while the run was alive, so a
  /// reader that learned to read one file reads the other. A map, so the
  /// two files do not import each other.
  final Map<String, Object?>? view;

  /// The session the run was in; `--resume` takes it back.
  final String session;

  /// The process exit code — the same number the harness gets.
  final int exitCode;

  /// The request's terminal state: completed, cancelled, rejected, failed.
  final String state;

  /// The result's stop reason (complete, cancelled, error), when a result
  /// exists; a rejected request has none.
  final String? stopReason;

  /// The operation's typed reason (`SessionResult.reason`), when it named
  /// one — `goal/judge-failed`, say.
  final String? reason;

  /// The sentence the CLI printed; empty for a clean exit.
  final String detail;

  /// Turns recorded in the session log at exit: the run's own for a fresh
  /// session, earlier ones included under `--continue`/`--resume`. Not the
  /// goal operation's own count (`GoalRunResult.turns`), which stays inside
  /// the plugin — it does not cross the result boundary; the log does.
  final int turns;

  /// The machine-facing name of why the run ended: the typed reason if
  /// the operation gave one, else the stop reason, else the request state.
  String get why => reason ?? stopReason ?? state;

  /// The record without its timestamp: what a writer compares to decide
  /// whether anything changed.
  Map<String, Object?> toMap() => {
        ...?view,
        'session': session,
        'exit_code': exitCode,
        'state': state,
        'stop_reason': stopReason,
        'reason': reason,
        'detail': detail,
        'turns': turns,
      };

  Map<String, Object?> toJson() => {
        ...toMap(),
        'at': DateTime.now().toUtc().toIso8601String(),
      };
}

/// Writes [status] to [path] atomically — a same-directory temp file
/// renamed onto the target — so a reader sees the previous file or the
/// whole new one, never a half of it.
///
/// The temp has a fixed name, `<path>.tmp`: the session store's lock (held
/// for the run) rules out a second run on the same store, so no other run
/// can be writing beside the same target.
Future<void> writeRunStatus(String path, RunStatus status) async {
  await File(path).parent.create(recursive: true);
  final tmp = File('$path.tmp');
  await tmp.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert(status.toJson())}\n',
      flush: true);
  try {
    await tmp.rename(path);
  } finally {
    try {
      if (await tmp.exists()) await tmp.delete();
    } catch (_) {
      // Cleanup must not hide the rename's own failure.
    }
  }
}

/// The exit path of a headless command run: the status file, then the
/// hook. Neither may change the run's exit code, so both are reported on
/// stderr and otherwise swallowed.
Future<void> finishRun({
  required String statusPath,
  required RunStatus status,
  String? onExit,
  required String workingDirectory,
  Future<void> Function(RunStatus status)? write,
}) async {
  // `write` lets the caller route the record through the live status
  // file's write queue (run_status_view.dart); the default writes alone.
  if (write != null) {
    await write(status);
  } else {
    try {
      await writeRunStatus(statusPath, status);
    } on FileSystemException catch (e) {
      stderr.writeln('tina: cannot write the run status $statusPath '
          '(${e.osError?.message ?? e.message})');
    }
  }
  if (onExit != null && onExit.trim().isNotEmpty) {
    await runOnExitHook(onExit,
        status: status, statusPath: statusPath, workingDirectory: workingDirectory);
  }
}

/// Runs the `--on-exit` hook: `/bin/sh -c [command]` in the workspace, the
/// shell the bash tool uses, git-hook style, with the run's end in its
/// environment — `TINA_EXIT_CODE`, `TINA_SESSION`, `TINA_REASON`
/// ([RunStatus.why]) and `TINA_STATUS` (the status file's path, for
/// everything else). Awaited for at most [limit]; whatever it printed by
/// then is already on stderr ([output], for a test that captures it): its
/// output streams there as it arrives, so stdout stays the run's own.
/// When the hook exits within the limit, its last lines are still read
/// to the end — Dart can report the exit before the pipes have drained —
/// within what remains of the limit. A hook still running after [limit]
/// is left to finish on its own: this function returns, and having
/// stopped listening, nothing here waits for it. Its exit is still
/// tracked by the VM, though — `bin/tina.dart` exits explicitly so a
/// lingering hook cannot hold the process open through the event loop.
Future<void> runOnExitHook(
  String command, {
  required RunStatus status,
  required String statusPath,
  required String workingDirectory,
  Duration limit = const Duration(seconds: 5),
  void Function(List<int> bytes)? output,
}) async {
  final Process process;
  try {
    process = await Process.start('/bin/sh', ['-c', command],
        workingDirectory: workingDirectory,
        environment: {
          ...Platform.environment,
          'TINA_EXIT_CODE': '${status.exitCode}',
          'TINA_SESSION': status.session,
          'TINA_REASON': status.why,
          'TINA_STATUS': statusPath,
        });
  } on ProcessException catch (e) {
    stderr.writeln('tina: --on-exit could not start (${e.message})');
    return;
  }
  // Bytes straight through: the hook owns its encoding.
  final sink = output ?? stderr.add;
  final outDone = Completer<void>(), errDone = Completer<void>();
  final out = process.stdout.listen(sink,
      onError: (Object _) {}, onDone: outDone.complete);
  final err = process.stderr.listen(sink,
      onError: (Object _) {}, onDone: errDone.complete);
  final clock = Stopwatch()..start();
  final exited = Completer<int?>();
  final timer = Timer(limit, () {
    if (!exited.isCompleted) exited.complete(null);
  });
  unawaited(process.exitCode.then((code) {
    if (!exited.isCompleted) exited.complete(code);
  }, onError: (Object _) {
    if (!exited.isCompleted) exited.complete(-1);
  }));
  final code = await exited.future;
  if (code != null) {
    // The hook exited: its output is complete in the pipe, but not
    // necessarily delivered yet. Wait for both streams to finish, within
    // what remains of the limit, so a quick hook's last lines are not
    // lost with the cancel (review follow-up 1). A stream that finished
    // before the exit is already complete — `asFuture` would hang on it.
    final remaining = limit - clock.elapsed;
    if (remaining > Duration.zero) {
      await Future.wait([outDone.future, errDone.future])
          .timeout(remaining, onTimeout: () => const <void>[]);
    }
  }
  timer.cancel();
  await out.cancel();
  await err.cancel();
  if (code == null) {
    stderr.writeln('tina: --on-exit still running after '
        '${limit.inSeconds} s; tina is not waiting for it');
    return;
  }
  if (code != 0) {
    stderr.writeln('tina: --on-exit exited with $code');
  }
}
