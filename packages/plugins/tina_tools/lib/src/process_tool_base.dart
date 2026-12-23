import 'dart:convert';

import 'package:tina_core/tina_core.dart';

import 'process_runner.dart';
import 'tool.dart';
import 'tool_input.dart';
import 'tool_output_budget.dart' show boundedUtf8Preview;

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
      outputLimit = outputLimitFrom(input,
          fallback: control?.maxOutputChars ?? defaultOutputChars);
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
    final timings = <String, int>{};
    final observer = control?.onTiming;
    control = (control ?? const ProcessControl()).copyWith(
      invocationEnvironment: invocationEnvironment,
      maxOutputChars: outputLimit,
      onTiming: (phase, elapsed) {
        timings[phase] = (timings[phase] ?? 0) + elapsed.inMilliseconds;
        observer?.call(phase, elapsed);
      },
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
        elapsed: watch.elapsed,
        maxOutputChars: outputLimit,
        timingsMs: Map.unmodifiable(timings));
  }

  /// Shared input validation: an optional timeout in seconds.
  Duration? timeoutFrom(Map<String, dynamic> input) {
    final secs = optionalInt(input, 'timeout');
    return secs == null ? null : Duration(seconds: secs);
  }
}

const defaultOutputChars = 24000;

int outputLimitFrom(Map<String, dynamic> input,
    {int fallback = defaultOutputChars}) {
  final value = input['max_output_chars'] ?? fallback;
  if (value is! int || value < 1000 || value > 64000) {
    throw const ToolValidationException(
        'max_output_chars must be between 1000 and 64000');
  }
  return value;
}

String boundedOutput(String output, int limit, {String? reference}) {
  final bytes = utf8.encode(output);
  if (bytes.length <= limit) return output;
  final notice =
      '\n… (output truncated from ${output.length} characters${reference == null ? '' : '; use process(action: "output", job_id: "$reference") to inspect retained output'}) …\n';
  return boundedUtf8Preview(bytes, limit, notice);
}

ToolResult processOutcomeResult(RunOutcome outcome,
    {Duration? elapsed,
    int maxOutputChars = defaultOutputChars,
    Map<String, int> timingsMs = const {}}) {
  return switch (outcome) {
    CommandRunning(:final id, :final output) => ToolResult(
        boundedOutput(
            'Process is still running. Job ID: $id. Use process with job_id and '
            'action status/wait/cancel; do not restart this command.\n$output',
            maxOutputChars,
            reference: id),
        elapsed: elapsed,
        timingsMs: timingsMs),
    CommandRefused(:final reason) =>
      ToolResult(reason, isError: true, elapsed: elapsed, timingsMs: timingsMs),
    CommandBlocked(:final reason) =>
      ToolResult(reason, isError: true, elapsed: elapsed, timingsMs: timingsMs),
    CommandCompleted(
      :final exitCode,
      :final stdout,
      :final stderr,
      :final cancelled,
      :final timedOut,
      :final outputReference
    ) =>
      ToolResult(
          _report(exitCode, stdout, stderr, maxOutputChars,
              reference: outputReference),
          isError: exitCode != 0 || cancelled || timedOut,
          elapsed: elapsed,
          timedOut: timedOut,
          emptyOutput: stdout.isEmpty && stderr.isEmpty,
          timingsMs: timingsMs),
  };
}

String _report(int exitCode, String stdout, String stderr, int limit,
    {String? reference}) {
  final out = stdout.trim();
  final err = stderr.trim();
  final outBytes = utf8.encode(out);
  final errBytes = utf8.encode(err);
  final header = 'exit code: $exitCode';
  final outLabel = out.isEmpty ? '' : '\n--- stdout ---\n';
  final errLabel = err.isEmpty ? '' : '\n--- stderr ---\n';
  final overhead = utf8.encode('$header$outLabel$errLabel').length;
  if (overhead + outBytes.length + errBytes.length <= limit) {
    return '$header$outLabel$out$errLabel$err';
  }

  final footer = reference == null
      ? ''
      : '\nUse process(action: "output", job_id: "$reference") to inspect retained output.';
  final available = limit - overhead - utf8.encode(footer).length;
  // Give both streams room for their first and last lines. A short stream
  // uses only what it needs, leaving the rest for the larger stream.
  final outBudget = (available - errBytes.length)
      .clamp(available ~/ 2, available)
      .clamp(0, outBytes.length);
  final errBudget = available - outBudget;
  return '$header$outLabel${_streamPreview(outBytes, outBudget)}'
      '$errLabel${_streamPreview(errBytes, errBudget)}$footer';
}

String _streamPreview(List<int> bytes, int budget) {
  if (bytes.length <= budget) return utf8.decode(bytes);
  return boundedUtf8Preview(
      bytes, budget, '\n… (output truncated from ${bytes.length} bytes) …\n');
}
