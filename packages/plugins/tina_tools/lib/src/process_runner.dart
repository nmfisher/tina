library;

import 'dart:async';
import 'dart:io';

import 'process_tree.dart';
import 'captured_process.dart';
import 'package:tina_mode/tina_mode.dart' show AuthorizationRequest;
import 'permissions.dart' show Approval;
import 'process_directory_access.dart';
export 'process_directory_access.dart';

/// One command the runner has been asked to run.
///
/// [command] is the program (looked up on `PATH`); [arguments] are passed
/// literally — no shell interprets them. The record is what the approver is
/// shown and what grants are matched against, so it carries exactly what
/// will run and nothing else.
typedef ProcessRequest = ({
  String command,
  List<String> arguments,
  String? workingDirectory,
  Map<String, String>? environment,
  String? stdin,
  Duration? timeout,
});

/// Permissions for a process invocation. Network opens access for the entire
/// subprocess tree; it does not relax filesystem confinement.
enum ProcessPermission {
  execution,
  network,
  unconfined,
  directoryAccess,
  workspaceWrite
}

/// What happened: the command ran to completion ([CommandCompleted]), the
/// permission boundary refused it before a process existed
/// ([CommandRefused]), or the OS sandbox stopped it mid-run
/// ([CommandBlocked]).
sealed class RunOutcome {
  const RunOutcome();
}

/// The command continues under a session-owned job manager.
final class CommandRunning extends RunOutcome {
  const CommandRunning(this.id, this.output);
  final String id;
  final String output;
}

/// The command ran (through the wrapped runner) and finished. A **non-zero
/// [exitCode] is a normal result, not a refusal** — the two must never be
/// confused: the model sees `exit code` + output and decides what to do,
/// exactly as it does with a failing build.
class CommandCompleted extends RunOutcome {
  final int exitCode;
  final String stdout;
  final String stderr;

  /// Why the runner allowed it — `'inside the session's writable directories'`, a
  /// grant note, or null. Purely informational; the model never needs it.
  final String? note;
  final bool cancelled;
  final bool timedOut;
  final String? outputReference;
  const CommandCompleted(
      {required this.exitCode,
      required this.stdout,
      required this.stderr,
      this.note,
      this.outputReference,
      this.cancelled = false,
      this.timedOut = false});
}

/// The boundary refused the command before any process started. [reason]
/// names the specific rule that decided, in the model's words — the same
/// discipline as a `SandboxViolation` message. Tools convert this into an
/// ordinary error result; they never re-throw it.
class CommandRefused extends RunOutcome {
  final String reason;
  const CommandRefused(this.reason);
}

/// The permission gate approved the command, **the operating system's
/// sandbox then stopped it**. Distinct from [CommandCompleted] (a bare
/// non-zero exit the model would read as "the tool failed, try again" —
/// but no retry inside the same jail can ever work) and from
/// [CommandRefused] (our gate's word, set before any process existed).
///
/// [reason] says what the kernel refused and names the sandbox as the
/// stopper, in the model's words.
class CommandBlocked extends RunOutcome {
  final String reason;
  const CommandBlocked(this.reason, {this.accessRequests = const []});
  final List<SandboxAccessRequest> accessRequests;
}

/// A diagnostic candidate, never authorization. Unknown access is not offered.
final class SandboxAccessRequest {
  const SandboxAccessRequest(this.path, {required this.write});
  final String path;
  final bool write;
}

/// Runs a command and returns its outcome. This is the seam; wrap it with
/// [SandboxedProcessRunner] for enforcement, or use [IoProcessRunner] raw
/// when a host decides permissions itself.
/// One review of the entire action, including permissions already granted.
/// The answer authorizes only [missingPermissions]; Always stores those for
/// this structured command in this session.
final class CommandApproval {
  CommandApproval({
    required this.reason,
    required Set<ProcessPermission> requiredPermissions,
    required Set<ProcessPermission> missingPermissions,
    this.networkReason,
    this.sandboxReason,
    this.authorization,
    this.invocationEnvironment = const {},
    this.readDirectory,
    this.directoryAccess = const ProcessDirectoryAccess.empty(),
    bool Function()? isActive,
  })  : isActive = isActive ?? _alwaysActive,
        requiredPermissions = Set.unmodifiable(requiredPermissions),
        missingPermissions = Set.unmodifiable(missingPermissions);

  final String reason;
  final Set<ProcessPermission> requiredPermissions;
  final Set<ProcessPermission> missingPermissions;
  final AuthorizationRequest? authorization;
  final Map<String, String> invocationEnvironment;
  final String? networkReason;
  final String? sandboxReason;
  final String? readDirectory;
  final ProcessDirectoryAccess directoryAccess;
  final bool Function() isActive;
  static bool _alwaysActive() => true;
}

abstract class ProcessRunner {
  Future<RunOutcome> run(ProcessRequest request, {ProcessControl? control});
}

/// An execution backend that can enforce per-invocation filesystem profiles.
abstract interface class ConfinedProcessRunner implements ProcessRunner {
  bool get confinesFilesystem;
}

/// Requirements, cancellation and output for one invocation. The permission
/// boundary sets authorization; wrappers preserve the other fields.
/// No loop or terminal dependency.
final class ProcessControl {
  const ProcessControl(
      {this.invocationEnvironment = const {},
      this.maxOutputChars = 24000,
      this.networkRequested = false,
      this.networkReason,
      this.networkAllowed = false,
      this.outsideSandboxRequested = false,
      this.sandboxReason,
      this.outsideSandboxAllowed = false,
      this.approvedHostEnvironment,
      this.approvedEnvironment,
      this.readDirectories = const [],
      this.writeDirectories = const [],
      this.approvedDirectories,
      this.readOnly = false,
      this.workspaceWriteAllowed,
      this.readOnlyRequested,
      this.outputDirectories = const [],
      this.isCancelled,
      this.whenCancelled,
      this.onOutput,
      this.whenInputPending,
      this.background = false,
      this.onStarted,
      this.onTiming});
  final Map<String, String> invocationEnvironment;
  final int maxOutputChars;
  final bool networkRequested;
  final String? networkReason;

  /// Authorization supplied by the permission boundary, never by tool input.
  final bool networkAllowed;
  final bool outsideSandboxRequested;
  final String? sandboxReason;

  /// Set by the permission boundary after authorization of host execution.
  /// An execution or network approval alone never sets this.
  final bool outsideSandboxAllowed;

  /// The filtered environment reviewed by the gate, frozen before approval.
  /// Tool input cannot supply this authorization snapshot.
  final Map<String, String>? approvedHostEnvironment;

  /// Filtered environment frozen by the permission boundary for this command.
  final Map<String, String>? approvedEnvironment;

  /// Requested additions, never authorization. The gate freezes and validates
  /// these before review. Tool calls reset any incoming authorization.
  final List<String> readDirectories;
  final List<String> writeDirectories;
  final ProcessDirectoryAccess? approvedDirectories;
  final bool readOnly;
  final bool? workspaceWriteAllowed;
  final bool? readOnlyRequested;
  final List<String> outputDirectories;
  final bool Function()? isCancelled;
  final Future<void>? whenCancelled;
  final void Function(String text, {bool isError})? onOutput;
  final Future<void>? whenInputPending;

  /// Return a job ID after approval and process startup, without waiting.
  final bool background;

  /// Called once the process exists, with its pid — the one moment the
  /// pid is known (jobs record it for a later resume).
  final void Function(int pid)? onStarted;
  final void Function(String phase, Duration elapsed)? onTiming;

  void reportTiming(String phase, Duration elapsed) {
    try {
      onTiming?.call(phase, elapsed);
    } catch (_) {/* observational */}
  }

  ProcessControl copyWith({
    Map<String, String>? invocationEnvironment,
    int? maxOutputChars,
    bool? networkRequested,
    String? networkReason,
    bool? networkAllowed,
    bool? outsideSandboxRequested,
    String? sandboxReason,
    bool? outsideSandboxAllowed,
    Map<String, String>? approvedHostEnvironment,
    Map<String, String>? approvedEnvironment,
    bool clearEnvironmentApproval = false,
    List<String>? readDirectories,
    List<String>? writeDirectories,
    ProcessDirectoryAccess? approvedDirectories,
    bool? readOnly,
    bool? workspaceWriteAllowed,
    bool? readOnlyRequested,
    List<String>? outputDirectories,
    bool clearDirectoryApproval = false,
    bool? background,
    void Function(String, Duration)? onTiming,
  }) =>
      ProcessControl(
        invocationEnvironment:
            invocationEnvironment ?? this.invocationEnvironment,
        maxOutputChars: maxOutputChars ?? this.maxOutputChars,
        networkRequested: networkRequested ?? this.networkRequested,
        networkReason: networkReason ?? this.networkReason,
        networkAllowed: networkAllowed ?? this.networkAllowed,
        outsideSandboxRequested:
            outsideSandboxRequested ?? this.outsideSandboxRequested,
        sandboxReason: sandboxReason ?? this.sandboxReason,
        outsideSandboxAllowed:
            outsideSandboxAllowed ?? this.outsideSandboxAllowed,
        approvedHostEnvironment: outsideSandboxAllowed == false
            ? null
            : approvedHostEnvironment ?? this.approvedHostEnvironment,
        approvedEnvironment: clearEnvironmentApproval
            ? null
            : approvedEnvironment ?? this.approvedEnvironment,
        readDirectories: readDirectories ?? this.readDirectories,
        writeDirectories: writeDirectories ?? this.writeDirectories,
        approvedDirectories: clearDirectoryApproval
            ? null
            : approvedDirectories ?? this.approvedDirectories,
        readOnly: readOnly ?? this.readOnly,
        workspaceWriteAllowed:
            workspaceWriteAllowed ?? this.workspaceWriteAllowed,
        readOnlyRequested: readOnlyRequested ?? this.readOnlyRequested,
        outputDirectories: outputDirectories ?? this.outputDirectories,
        isCancelled: isCancelled,
        whenCancelled: whenCancelled,
        onOutput: onOutput,
        whenInputPending: whenInputPending,
        background: background ?? this.background,
        onStarted: onStarted,
        onTiming: onTiming ?? this.onTiming,
      );
}

/// Owns the spawned process until exit or cancellation cleanup has completed.
class IoProcessRunner implements ProcessRunner {
  const IoProcessRunner();

  @override
  Future<RunOutcome> run(ProcessRequest request,
      {ProcessControl? control}) async {
    if ((control?.readDirectories.isNotEmpty == true ||
            control?.writeDirectories.isNotEmpty == true) &&
        control?.approvedDirectories == null) {
      return const CommandRefused('Directory access has not been approved.');
    }
    if (control?.outsideSandboxRequested == true &&
        (control?.outsideSandboxAllowed != true ||
            control?.networkAllowed != true)) {
      return const CommandRefused(
          'Outside-sandbox execution denied: explicit approval for host '
          'filesystem and network access is required.');
    }
    if (control?.networkRequested == true && control?.networkAllowed != true) {
      return const CommandRefused(
          'Network access denied: no permission boundary approved this command.');
    }
    CommandCompleted stopped(String reason, String out, String err) =>
        CommandCompleted(
            exitCode: -9,
            stdout: out,
            stderr: '$err${err.isEmpty ? '' : '\n'}$reason: command stopped',
            note: reason,
            cancelled: reason == 'cancelled',
            timedOut: reason == 'timeout');
    if (control?.isCancelled?.call() == true)
      return stopped('cancelled', '', '');
    final environment = control?.approvedEnvironment == null &&
            control?.invocationEnvironment.isNotEmpty == true
        ? {
            ...(request.environment ?? Platform.environment),
            ...control!.invocationEnvironment
          }
        : request.environment;
    final spawnWatch = Stopwatch()..start();
    final Process process;
    try {
      process = await startCapturedProcess(request.command, request.arguments,
          workingDirectory: request.workingDirectory,
          environment: environment,
          includeParentEnvironment: environment == null);
    } on ProcessException catch (e) {
      return CommandCompleted(
          exitCode: 127, stdout: '', stderr: e.message, note: 'spawn failed');
    } finally {
      control?.reportTiming('spawn', spawnWatch.elapsed);
    }
    final runtimeWatch = Stopwatch()..start();
    final out = _CapturedOutput();
    control?.onStarted?.call(process.pid);
    final err = _CapturedOutput();
    final drained = <Future<void>>[];
    final subscriptions = <StreamSubscription<String>>[];
    void capture(
        Stream<List<int>> stream, _CapturedOutput buffer, bool isError) {
      final done = Completer<void>();
      drained.add(done.future);
      subscriptions.add(stream.transform(systemEncoding.decoder).listen((text) {
        buffer.add(text);
        try {
          control?.onOutput?.call(text, isError: isError);
        } catch (_) {
          // An observer cannot abandon ownership of the child.
        }
      }, onDone: () {
        if (!done.isCompleted) done.complete();
      }, onError: (Object error) {
        buffer.add('\noutput read failed: $error');
        if (!done.isCompleted) done.complete();
      }));
    }

    capture(process.stdout, out, false);
    capture(process.stderr, err, true);
    final stop = Completer<String>();
    final finished = Completer<void>();
    void requestStop(String reason) {
      if (!finished.isCompleted && !stop.isCompleted) stop.complete(reason);
    }

    final timer = Timer(request.timeout ?? const Duration(minutes: 10),
        () => requestStop('timeout'));
    final cancelled = control?.whenCancelled;
    if (cancelled != null) {
      // Release the invocation's callback state when it completes normally.
      unawaited(Future.any([cancelled, finished.future]).then((_) {
        if (!finished.isCompleted) requestStop('cancelled');
      }));
    }
    if (control?.isCancelled?.call() == true) requestStop('cancelled');
    Future<void> feedInput() async {
      try {
        if (request.stdin != null) process.stdin.write(request.stdin);
        await process.stdin.close();
      } on IOException {
        // Commands may close stdin early (including while being cancelled).
      }
    }

    unawaited(feedInput());
    try {
      final exit = process.exitCode;
      final result = await Future.any<Object>([exit, stop.future]);
      if (result is String) {
        await killProcessTree(process.pid);
        await exit;
      }
      // A background descendant can inherit the pipes after its parent exits.
      // Do not let those descriptors park the agent indefinitely.
      await Future.wait(drained)
          .timeout(const Duration(seconds: 1), onTimeout: () => []);
      return result is String
          ? stopped(result, out.text, err.text)
          : CommandCompleted(
              exitCode: result as int, stdout: out.text, stderr: err.text);
    } finally {
      control?.reportTiming('subprocess', runtimeWatch.elapsed);
      finished.complete();
      timer.cancel();
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    }
  }
}

/// Keep a bounded tail even when a subprocess floods its output pipes.
final class _CapturedOutput {
  static const limit = 1024 * 1024;
  String _text = '';
  bool _truncated = false;
  void add(String text) {
    _text += text;
    if (_text.length > limit) {
      _truncated = true;
      _text = _text.substring(_text.length - limit);
    }
  }

  String get text =>
      '${_truncated ? '[earlier output truncated]\n' : ''}$_text';
}

/// Who answers a command approval ask; see
/// [SandboxedProcessRunner.commandApprover]. A typedef so the portable
/// tools surface can name the type without the io-bound runner file.
typedef ProcessCommandApprover = Future<Approval> Function(
    ProcessRequest request, CommandApproval approval);
