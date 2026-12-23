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

  /// Run one request and shape the outcome for the model.
  Future<ToolResult> runRequest(ProcessRequest request,
      {ProcessControl? control, Map<String, dynamic> input = const {}}) async {
    bool? readOnly;
    late final Map<String, String> invocationEnvironment;
    late final int outputLimit;
    bool network;
    bool background;
    bool outsideSandbox;
    String reason;
    String sandboxReason;
    List<String> readDirectories;
    List<String> writeDirectories;
    try {
      invocationEnvironment = processEnvironment(input);
      outputLimit = outputLimitFrom(input);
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
      invocationEnvironment: invocationEnvironment,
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
    return processOutcomeResult(outcome,
        elapsed: watch.elapsed, maxOutputChars: outputLimit);
  }

  /// Shared input validation: an optional timeout in seconds.
  Duration? timeoutFrom(Map<String, dynamic> input) {
    final secs = optionalInt(input, 'timeout');
    return secs == null ? null : Duration(seconds: secs);
  }
}

const defaultOutputChars = 24000;

int outputLimitFrom(Map<String, dynamic> input) {
  final value = input['max_output_chars'] ?? defaultOutputChars;
  if (value is! int || value < 1000 || value > 64000) {
    throw const ToolValidationException(
        'max_output_chars must be between 1000 and 64000');
  }
  return value;
}

String boundedOutput(String output, int limit, {String? reference}) {
  if (output.length <= limit) return output;
  final notice =
      '\n… (output truncated from ${output.length} characters${reference == null ? '' : '; use process(action: "output", job_id: "$reference") to inspect retained output'}) …\n';
  final remaining = (limit - notice.length).clamp(0, limit);
  final head = remaining ~/ 2;
  return '${output.substring(0, head)}$notice${output.substring(output.length - (remaining - head))}';
}

ToolResult processOutcomeResult(RunOutcome outcome,
    {Duration? elapsed, int maxOutputChars = defaultOutputChars}) {
  return switch (outcome) {
    CommandRunning(:final id, :final output) => ToolResult(
        'Process is still running. Job ID: $id. Use process with job_id and '
        'action status/wait/cancel; do not restart this command.\n${boundedOutput(output, maxOutputChars, reference: id)}',
        elapsed: elapsed),
    CommandRefused(:final reason) => ToolResult.error(reason),
    CommandBlocked(:final reason) => ToolResult.error(reason),
    CommandCompleted(
      :final exitCode,
      :final stdout,
      :final stderr,
      :final cancelled,
      :final timedOut,
      :final outputReference
    ) =>
      ToolResult(
          boundedOutput(_report(exitCode, stdout, stderr), maxOutputChars,
              reference: outputReference),
          isError: exitCode != 0 || cancelled || timedOut,
          elapsed: elapsed,
          timedOut: timedOut,
          emptyOutput: stdout.isEmpty && stderr.isEmpty),
  };
}

String _report(int exitCode, String stdout, String stderr) {
  final buf = StringBuffer('exit code: $exitCode');
  if (stdout.trim().isNotEmpty) {
    buf.write('\n--- stdout ---\n${stdout.trim()}');
  }
  if (stderr.trim().isNotEmpty) {
    buf.write('\n--- stderr ---\n${stderr.trim()}');
  }
  return buf.toString();
}
