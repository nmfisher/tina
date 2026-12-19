import 'package:tina_core/tina_core.dart';

import 'process_runner.dart';
import 'tool.dart';
import 'tool_input.dart';

/// Shared plumbing for the two process tools: validate input, run one
/// request through the runner, and translate the outcome into a tool result.
///
/// The translation is the whole contract with the model: a
/// [CommandRefused] becomes an **ordinary error result carrying the reason**
/// — exactly how the file tools surface a `SandboxViolation` — so the model
/// reads why it was refused as the tool result for that call. A
/// [CommandBlocked] (the OS sandbox stopped a command the gate approved)
/// becomes an error result too, but names the sandbox as the stopper: the
/// model must not read it as an ordinary failure and retry the same thing.
/// A completed run is reported even when the exit code is non-zero: a
/// failing command is a normal result, not a refusal, and the two must not
/// be confused.
abstract class ProcessToolBase implements Tool {
  /// The runner this tool starts processes through. Enforcement (mode,
  /// writable directories, approver, grants, the OS jail) lives on the
  /// runner; the tool has none.
  ProcessRunner get runner;

  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control});

  Duration get defaultTimeout => const Duration(minutes: 10);

  /// Run one request and shape the outcome for the model. [pipefail]
  /// marks a request the bash tool ran under bash's pipefail mode AND
  /// whose script contains a pipeline: the one case where an exit code
  /// is read with pipeline semantics (see [processOutcomeResult]).
  Future<ToolResult> runRequest(ProcessRequest request,
      {ProcessControl? control,
      Map<String, dynamic> input = const {},
      bool pipefail = false}) async {
    bool? readOnly;
    bool network;
    bool background;
    bool outsideSandbox;
    String reason;
    String sandboxReason;
    List<String> readDirectories;
    List<String> writeDirectories;
    try {
      final access = input['access'];
      if (access != null &&
          !{'read-only', 'workspace-write'}.contains(access)) {
        throw const ToolValidationException(
            'access must be read-only or workspace-write');
      }
      readOnly = access == null ? null : access == 'read-only';
      network = optionalBool(input, 'network') ?? false;
      background = optionalBool(input, 'background') ?? false;
      if (input.containsKey('outside_sandbox') &&
          input['outside_sandbox'] is! bool) {
        throw const ToolValidationException(
            'outside_sandbox must be a boolean');
      }
      outsideSandbox = optionalBool(input, 'outside_sandbox') ?? false;
      reason = network ? requiredString(input, 'network_reason') : '';
      sandboxReason =
          outsideSandbox ? requiredString(input, 'sandbox_reason') : '';
      if (outsideSandbox && sandboxReason.trim().isEmpty) {
        throw const ToolValidationException('sandbox_reason is required');
      }
      List<String> directories(String key) {
        final raw = input[key];
        if (raw == null) return const [];
        if (raw is! List ||
            raw.length > 32 ||
            raw.any((value) =>
                value is! String ||
                value.trim().isEmpty ||
                value.contains('\u0000'))) {
          throw ToolValidationException(
              '$key must contain at most 32 directory paths');
        }
        return List<String>.unmodifiable(raw.cast<String>());
      }

      readDirectories = directories('read_directories');
      writeDirectories = directories('write_directories');
    } on ToolValidationException catch (e) {
      return ToolResult.error(e.message);
    }
    // Declare requirements; the runner reviews the whole invocation once.
    control = (control ?? const ProcessControl()).copyWith(
      readOnlyRequested: readOnly,
      networkRequested: network,
      networkReason: reason,
      networkAllowed: false,
      outsideSandboxRequested: outsideSandbox,
      sandboxReason: sandboxReason,
      outsideSandboxAllowed: false,
      readDirectories: readDirectories,
      writeDirectories: writeDirectories,
      clearDirectoryApproval: true,
      background: background,
    );
    final watch = Stopwatch()..start();
    final outcome = await runner.run(request, control: control);
    watch.stop();
    return processOutcomeResult(outcome, elapsed: watch.elapsed, pipefail: pipefail);
  }

  /// Shared input validation: an optional timeout in seconds.
  Duration? timeoutFrom(Map<String, dynamic> input) {
    final secs = optionalInt(input, 'timeout');
    return secs == null ? null : Duration(seconds: secs);
  }
}

/// The exit code of a process killed by SIGPIPE (128 + 13): a pipeline's
/// producer whose consumer closed the pipe early.
const sigpipeExitCode = 141;

/// The one demotion in a completed result. Under pipefail, bash reports
/// the RIGHTMOST non-zero stage of a pipeline; a producer cut short by
/// its consumer (`yes | head`, `find | head`, `cmd | grep -q`) ends by
/// SIGPIPE, so when the exit code is 141 every stage to its right exited
/// 0 — the last command included. That is the command succeeding, with a
/// fact worth a line: the result reports exit code 0 with an
/// informational note, never an error block. Every other non-zero exit
/// is what it always was.
ToolResult processOutcomeResult(RunOutcome outcome,
    {Duration? elapsed, bool pipefail = false}) {
  return switch (outcome) {
    CommandRunning(:final id, :final output) => ToolResult(
        'Process is still running. Job ID: $id. Use process with job_id and '
        'action status/wait/cancel; do not restart this command.\n$output',
        elapsed: elapsed),
    CommandRefused(:final reason) => ToolResult.error(reason),
    CommandBlocked(:final reason) => ToolResult.error(reason),
    CommandCompleted(
      :final exitCode,
      :final stdout,
      :final stderr,
      :final cancelled,
      :final timedOut
    ) =>
      _completed(exitCode, stdout, stderr,
          cancelled: cancelled,
          timedOut: timedOut,
          pipefail: pipefail,
          elapsed: elapsed),
  };
}

ToolResult _completed(int exitCode, String stdout, String stderr,
    {required bool cancelled,
    required bool timedOut,
    required bool pipefail,
    Duration? elapsed}) {
  final cut = pipefail &&
      exitCode == sigpipeExitCode &&
      !cancelled &&
      !timedOut;
  return ToolResult(
      _report(cut ? 0 : exitCode, stdout, stderr,
          note: cut
              ? 'pipeline: a stage ended by SIGPIPE ($sigpipeExitCode) as its '
                  'consumer closed the pipe early (for example `| head`); every '
                  'later stage, the last command included, exited 0.'
              : null),
      isError: (exitCode != 0 && !cut) || cancelled || timedOut,
      elapsed: elapsed,
      timedOut: timedOut,
      emptyOutput: stdout.isEmpty && stderr.isEmpty);
}

String _report(int exitCode, String stdout, String stderr, {String? note}) {
  final buf = StringBuffer('exit code: $exitCode');
  if (stdout.trim().isNotEmpty) {
    buf.write('\n--- stdout ---\n${stdout.trim()}');
  }
  if (stderr.trim().isNotEmpty) {
    buf.write('\n--- stderr ---\n${stderr.trim()}');
  }
  if (note != null) {
    buf.write('\nnote: $note');
  }
  return buf.toString();
}
