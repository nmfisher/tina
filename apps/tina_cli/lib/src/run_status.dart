/// How a headless run's end is made observable without polling a process:
/// a status file next to the session store, written once at exit, and an
/// optional `--on-exit` hook told the same thing through its environment.
/// Both are the CLI's. Nothing here touches the session log, which stays
/// the record of *what happened*; this is the record of *how the run
/// ended* — written once, never rewritten while a run is in flight (the
/// rule the antigravity-1641 review sets for any task log).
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
/// environment both carry it.
final class RunStatus {
  const RunStatus({
    required this.session,
    required this.exitCode,
    required this.state,
    this.stopReason,
    this.reason,
    this.detail = '',
    required this.turns,
  });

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
  /// session, earlier ones included under `--continue`/`--resume`.
  final int turns;

  /// The machine-facing name of why the run ended: the typed reason if
  /// the operation gave one, else the stop reason, else the request state.
  String get why => reason ?? stopReason ?? state;

  Map<String, Object?> toJson() => {
        'session': session,
        'exit_code': exitCode,
        'state': state,
        'stop_reason': stopReason,
        'reason': reason,
        'detail': detail,
        'turns': turns,
        'at': DateTime.now().toUtc().toIso8601String(),
      };
}

/// Writes [status] to [path] atomically — a same-directory temp file
/// renamed onto the target — so a reader sees the previous file or the
/// whole new one, never a half of it.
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
}) async {
  try {
    await writeRunStatus(statusPath, status);
  } on FileSystemException catch (e) {
    stderr.writeln('tina: cannot write the run status $statusPath '
        '(${e.osError?.message ?? e.message})');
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
/// everything else). Awaited for at most [limit]; a hook still running
/// after that is left to finish on its own and never holds the exit open.
/// Its output goes to stderr, so stdout stays the run's own.
Future<void> runOnExitHook(
  String command, {
  required RunStatus status,
  required String statusPath,
  required String workingDirectory,
  Duration limit = const Duration(seconds: 5),
}) async {
  // A timer that is cancelled when the hook finishes (Future.timeout would
  // keep its timer alive for the whole limit, holding the exit open).
  final settled = Completer<ProcessResult?>();
  final timer = Timer(limit, () {
    if (!settled.isCompleted) settled.complete(null);
  });
  try {
    unawaited(Process.run('/bin/sh', ['-c', command],
            workingDirectory: workingDirectory,
            environment: {
              ...Platform.environment,
              'TINA_EXIT_CODE': '${status.exitCode}',
              'TINA_SESSION': status.session,
              'TINA_REASON': status.why,
              'TINA_STATUS': statusPath,
            })
        .then(
          (result) {
            if (!settled.isCompleted) settled.complete(result);
          },
          onError: (Object error, StackTrace stackTrace) {
            if (!settled.isCompleted) {
              settled.completeError(error, stackTrace);
            }
          },
        ));
    final result = await settled.future;
    if (result == null) {
      stderr.writeln('tina: --on-exit still running after '
          '${limit.inSeconds} s; tina is not waiting for it');
      return;
    }
    if (result.exitCode != 0) {
      stderr.writeln('tina: --on-exit exited with ${result.exitCode}');
    }
    for (final output in [result.stdout, result.stderr]) {
      if (output is String && output.isNotEmpty) stderr.write(output);
    }
  } on ProcessException catch (e) {
    stderr.writeln('tina: --on-exit could not start (${e.message})');
  } finally {
    timer.cancel();
  }
}
