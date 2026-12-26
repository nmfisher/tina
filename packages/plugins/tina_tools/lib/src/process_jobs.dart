import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tina_core/tina_core.dart';
import 'shell_request.dart';
import 'tool_descriptions.dart';
import 'process_runner.dart';
import 'process_tool_base.dart';
import 'tool.dart';
import 'tool_input.dart';

enum _Wake { input, cancelled, timer, background }

/// One job's record, as the session log keeps it (`tina/tools` state,
/// key `process-jobs`): enough for a resumed session to say what became
/// of a job that was running when the last process stopped — honestly,
/// without pretending to be attached to it. Value type; JSON round trip.
final class JobRecord {
  const JobRecord({
    required this.id,
    required this.command,
    required this.pid,
    required this.startedAt,
    required this.workspace,
    required this.seq,
    this.pidStart,
    this.exitCode,
    this.exitedAt,
  });

  final String id;

  /// What was run: the script for a shell string, else the argv.
  final String command;

  final int pid;

  /// ISO-8601 UTC.
  final String startedAt;
  final String workspace;

  /// The log position the job was first recorded at: a cut to `toSeq`
  /// drops every record with `seq >= toSeq`, as it drops the turns that
  /// launched them.
  final int seq;

  /// The process's start time as `/proc/<pid>/stat` field 22 (clock
  /// ticks), where the platform has it: a live pid with another start
  /// time is a different process (pid reuse). Null elsewhere.
  final int? pidStart;
  final int? exitCode;
  final String? exitedAt;

  bool get exited => exitCode != null;

  JobRecord exiting(int code, String at) => JobRecord(
      id: id, command: command, pid: pid, startedAt: startedAt, workspace: workspace, seq: seq, pidStart: pidStart, exitCode: code, exitedAt: at);

  Map<String, Object?> toJson() => {
        'id': id,
        'command': command,
        'pid': pid,
        'started_at': startedAt,
        'workspace': workspace,
        'seq': seq,
        if (pidStart != null) 'pid_start': pidStart,
        if (exitCode != null) 'exit_code': exitCode,
        if (exitedAt != null) 'exited_at': exitedAt,
      };

  /// Null for a shape this reader does not know: an old or foreign
  /// record is skipped, never guessed at.
  static JobRecord? fromJson(Object? json) {
    if (json is! Map) return null;
    int? intAt(String key) {
      final v = json[key];
      return v is int ? v : v is num ? v.toInt() : null;
    }

    String? stringAt(String key) {
      final v = json[key];
      return v is String ? v : null;
    }

    final id = stringAt('id'),
        command = stringAt('command'),
        startedAt = stringAt('started_at'),
        workspace = stringAt('workspace');
    final pid = intAt('pid'), seq = intAt('seq');
    if (id == null || command == null || startedAt == null || workspace == null || pid == null || seq == null) {
      return null;
    }
    return JobRecord(
        id: id,
        command: command,
        pid: pid,
        startedAt: startedAt,
        workspace: workspace,
        seq: seq,
        pidStart: intAt('pid_start'),
        exitCode: intAt('exit_code'),
        exitedAt: stringAt('exited_at'));
  }
}

final class _Job {
  _Job(this.id);
  final String id;
  final cancel = Completer<void>();
  final started = Completer<void>();
  late Future<RunOutcome> done;
  RunOutcome? outcome;
  bool detached = false;
  String output = '';

  /// A job known only from its record: the process that owned it is gone.
  /// No pipes, no `done`; it can be described, not waited on or cancelled.
  bool restored = false;
  int? pid;
  void stop() {
    if (!cancel.isCompleted) cancel.complete();
  }

  void capture(String text, bool error) {
    output += '${error ? '[stderr] ' : ''}$text';
    if (output.length > 65536) output = output.substring(output.length - 65536);
  }
}

/// The `process-jobs` state key, as the tools plugin writes it.
const jobRecordsKey = 'process-jobs';

/// Job lifetimes belong to this plugin, independently of a foreground turn.
/// The inner runner still performs every permission and sandbox check.
///
/// Records survive the process: every job that detaches (background true,
/// or new input yielding to it) is recorded — id, what ran, pid, when,
/// where — through [onChange], which the tools plugin turns into one
/// `tina/tools` state snapshot in the session log (the log is the only
/// writer; the plugin never keeps a second file). A resumed session
/// restores them with [restore] and the `process` tool reports what
/// became of each, with a liveness check on the pid: "started before the
/// last stop; no longer attached". Nothing re-attaches to a pipe.
final class ProcessJobs implements ProcessRunner {
  ProcessJobs(this.inner,
      {this.workspace, this.onChange, this.currentSeq});
  static int _nextOwner = 0;
  final _owner =
      '${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}-${++_nextOwner}';
  final ProcessRunner inner;

  /// The directory jobs run in by default, for the record.
  final String? workspace;

  /// The log position for a new record; the plugin supplies `loop.seq`.
  int Function()? currentSeq;

  /// Called with the whole record set whenever it changes. Set by the
  /// plugin at mount; null when nobody persists (tests, a loop-less host).
  void Function(List<JobRecord>)? onChange;
  void Function(String id, CommandCompleted result)? onRetainOutput;
  CommandCompleted? Function(String id)? loadRetainedOutput;
  final List<JobRecord> _records = [];
  final _jobs = <String, _Job>{};
  final _outputHistory = <String, (int, CommandCompleted)>{};
  static const _outputHistoryLimit = 16;
  int _next = 0;
  bool _closed = false;

  /// The records as the log would keep them, oldest first.
  List<JobRecord> get records => List.unmodifiable(_records);

  void cancelAll({bool runningOnly = false}) {
    for (final job in _jobs.values) {
      if (!runningOnly || job.started.isCompleted) job.stop();
    }
  }

  /// Records from a previous process, as the log kept them. A record
  /// that says the job exited stays a record (the tool answers with its
  /// exit code); one that was still running becomes a restored job: the
  /// pid is checked when asked about, never assumed.
  void restore(Iterable<JobRecord> records) {
    for (final record in records) {
      if (_records.any((r) => r.id == record.id)) continue;
      _records.add(record);
      if (record.exited) continue;
      final job = _Job(record.id)
        ..restored = true
        ..detached = true
        ..pid = record.pid;
      job.started.complete();
      _jobs[record.id] = job;
    }
  }

  /// A cut to [toSeq]: the records first written at or after it go, with
  /// the live jobs behind them stopped — the rewind rejected that work.
  void cut(int toSeq) {
    _outputHistory.removeWhere((_, entry) => entry.$1 >= toSeq);
    final dropped = _records.where((r) => r.seq >= toSeq).toList();
    if (dropped.isEmpty) return;
    for (final record in dropped) {
      _records.remove(record);
      final job = _jobs.remove(record.id);
      job?.stop();
    }
    _changed();
  }

  /// Closing: the exits of stopped jobs are still recorded, but a store
  /// that has already shut down under us is not an error to surface.
  bool _closing = false;

  void _changed() {
    final notify = onChange;
    if (notify == null) return;
    if (_closing) {
      try {
        notify(records);
      } catch (_) {
        // The loop or its store is gone; the record stays in memory.
      }
      return;
    }
    notify(records);
  }

  static String _commandLine(ProcessRequest request) {
    final script = shellScriptOf(request);
    return script ?? [request.command, ...request.arguments].join(' ');
  }

  /// The process's start time from `/proc` (clock ticks), where /proc
  /// exists; null elsewhere and for a pid that is already gone.
  static int? _pidStart(int pid) {
    if (!Platform.isLinux) return null;
    try {
      final stat = File('/proc/$pid/stat').readAsStringSync();
      final fields = stat.substring(stat.lastIndexOf(')') + 2).split(RegExp(r'\s+'));
      // state ppid pgrp session tty_nr tpgid flags minflt cminflt
      // majflt cmajflt utime stime cutime cstime priority nice
      // num_threads itrealvalue starttime — field 22 of the stat line,
      // index 19 after `comm` closes (fields[0] is the state, field 3).
      return int.tryParse(fields[19]);
    } catch (_) {
      return null;
    }
  }

  /// A live PID alone cannot identify a restored job.
  static ({bool alive, bool same}) liveness(JobRecord record) {
    final state = _probe(record);
    return (alive: state.alive == true, same: state.same == true);
  }

  // null distinguishes an unavailable check from evidence of exit or reuse.
  static ({bool? alive, bool? same}) _probe(JobRecord record) {
    const unknown = (alive: null, same: null);
    if (record.pid <= 0) return unknown;
    if (Platform.isLinux) {
      try {
        final stat = File('/proc/${record.pid}/stat').readAsStringSync();
        final end = stat.lastIndexOf(')');
        if (end < 0 || end + 2 >= stat.length) return unknown;
        final fields = stat.substring(end + 2).split(RegExp(r'\s+'));
        final start = fields.length > 19 ? int.tryParse(fields[19]) : null;
        return (
          alive: fields.first != 'Z' && fields.first != 'X',
          same: record.pidStart == null || start == null
              ? null : start == record.pidStart,
        );
      } on FileSystemException catch (e) {
        if (e.osError?.errorCode == 2) return (alive: false, same: null);
        return unknown;
      }
    }
    try {
      final result = Process.runSync('ps', ['-p', '${record.pid}', '-o', 'pid=']);
      if (result.exitCode == 0) return (alive: true, same: null);
      if (result.exitCode == 1 && result.stderr.toString().trim().isEmpty) {
        return (alive: false, same: null);
      }
    } on ProcessException {
      return unknown;
    }
    return unknown;
  }

  @override
  Future<RunOutcome> run(ProcessRequest request,
      {ProcessControl? control}) async {
    if (_closed) return const CommandRefused('process jobs are closed');
    final job = _Job('process-$_owner-${++_next}');
    _jobs[job.id] = job;
    final commandLine = _commandLine(request);
    job.done = Future.sync(() => inner.run(request,
        control: ProcessControl(
          invocationEnvironment: control?.invocationEnvironment ?? const {},
          maxOutputChars: control?.maxOutputChars ?? defaultOutputChars,
          readOnlyRequested: control?.readOnlyRequested,
          networkRequested: control?.networkRequested ?? false,
          networkReason: control?.networkReason,
          networkAllowed: control?.networkAllowed ?? false,
          outsideSandboxRequested: control?.outsideSandboxRequested ?? false,
          sandboxReason: control?.sandboxReason,
          outsideSandboxAllowed: control?.outsideSandboxAllowed ?? false,
          approvedHostEnvironment: control?.approvedHostEnvironment,
          readDirectories: control?.readDirectories ?? const [],
          writeDirectories: control?.writeDirectories ?? const [],
          approvedDirectories: control?.approvedDirectories,
          isCancelled: () => job.cancel.isCompleted,
          whenCancelled: job.cancel.future,
          onStarted: (pid) {
            job.pid = pid;
            if (!job.started.isCompleted) {
              job.started.complete();
              // The record exists from the moment the process does, so
              // a stop between now and the detach still finds it.
              _records.add(JobRecord(
                  id: job.id,
                  command: commandLine,
                  pid: pid,
                  startedAt: DateTime.now().toUtc().toIso8601String(),
                  workspace: request.workingDirectory ?? workspace ?? Directory.current.path,
                  seq: currentSeq?.call() ?? 0,
                  pidStart: _pidStart(pid)));
            }
            control?.onStarted?.call(pid);
          },
          onTiming: control?.onTiming,
          onOutput: (text, {isError = false}) {
            job.capture(text, isError);
            if (!job.detached) control?.onOutput?.call(text, isError: isError);
          },
        ))).then((result) {
      job.outcome = result;
      _exited(job, result);
      if (result is CommandCompleted &&
          _jobs.containsKey(job.id) &&
          utf8.encode(result.stdout).length +
                  utf8.encode(result.stderr).length +
                  48 >
              (control?.maxOutputChars ?? defaultOutputChars)) {
        // The output channels are already bounded by the process runner.
        // Save each oversized result once, independently of the live job.
        if (!_closing) onRetainOutput?.call(job.id, result);
      }
      return result;
    }, onError: (Object error) {
      final result = CommandCompleted(
          exitCode: 127, stdout: '', stderr: 'process failed: $error');
      job.outcome = result;
      _exited(job, result);
      return result;
    });
    if (control?.isCancelled?.call() == true) job.stop();
    final cancellation = control?.whenCancelled;
    if (cancellation != null) {
      unawaited(Future.any([cancellation, job.done]).then((_) {
        if (!job.detached && control?.isCancelled?.call() == true) job.stop();
      }));
    }
    var result = await _wait(job, control);
    if (result is CommandCompleted &&
        utf8.encode(result.stdout).length +
                utf8.encode(result.stderr).length +
                48 >
            1000) {
      final record = _records.where((r) => r.id == job.id).firstOrNull;
      final retained = CommandCompleted(
          exitCode: result.exitCode,
          stdout: result.stdout,
          stderr: result.stderr,
          note: result.note,
          timedOut: result.timedOut,
          cancelled: result.cancelled,
          outputReference: job.id);
      _outputHistory[job.id] =
          (record?.seq ?? currentSeq?.call() ?? 0, retained);
      while (_outputHistory.length > _outputHistoryLimit) {
        _outputHistory.remove(_outputHistory.keys.first);
      }
      result = retained;
    }
    if (result is! CommandRunning) {
      _jobs.remove(job.id);
      // A job that never detached and has exited needs no record: the
      // tool result carries everything about it.
      if (!job.detached) _records.removeWhere((r) => r.id == job.id);
    }
    _changed();
    return result;
  }

  void _exited(_Job job, RunOutcome result) {
    final index = _records.indexWhere((r) => r.id == job.id);
    if (index < 0) return;
    final code = result is CommandCompleted
        ? result.exitCode
        : result is CommandRefused
            ? 126
            : 127;
    _records[index] =
        _records[index].exiting(code, DateTime.now().toUtc().toIso8601String());
    _changed();
  }

  Future<RunOutcome> _wait(_Job job, ProcessControl? control,
      {Duration? duration}) async {
    if (job.outcome != null) return job.outcome!;
    final wake = <Future<Object?>>[job.done];
    if (control?.background == true) {
      wake.add(job.started.future.then((_) => _Wake.background));
    }
    final pending = control?.whenInputPending;
    if (pending != null) {
      // Never call an awaiting permission decision a running process.
      wake.add(
          job.started.future.then((_) => pending).then((_) => _Wake.input));
    }
    Timer? timer;
    if (duration != null) {
      final elapsed = Completer<void>();
      timer = Timer(duration, elapsed.complete);
      wake.add(elapsed.future.then((_) => _Wake.timer));
    }
    final cancellation = control?.whenCancelled;
    if (cancellation != null)
      wake.add(cancellation.then((_) => _Wake.cancelled));
    try {
      final result = await Future.any(wake);
      if (result == _Wake.cancelled || control?.isCancelled?.call() == true) {
        if (!job.detached) {
          job.stop();
          return await job.done;
        }
        return const CommandCompleted(
            exitCode: -9,
            stdout: '',
            stderr: 'cancelled waiting for process',
            cancelled: true);
      }
      if (result is RunOutcome) return result;
      if (job.outcome != null) return job.outcome!;
      job.detached = true;
      _changed();
      return CommandRunning(job.id, job.output);
    } finally {
      timer?.cancel();
    }
  }

  /// What a resumed session can say about a job it no longer owns.
  ToolResult _describeRestored(JobRecord record) {
    final live = _probe(record);
    final state = switch (live) {
      (alive: false, same: _) => 'The process (pid ${record.pid}) is no longer running.',
      (alive: true, same: false) =>
        "A different process now has pid ${record.pid}. The job's process is gone.",
      (alive: true, same: true) =>
        'The process (pid ${record.pid}) is still running. tina is no longer attached to it.',
      _ => 'Unable to verify the identity of pid ${record.pid}. '
          'Check the process and its logs before taking any action.',
    };
    return ToolResult(
        'Job ${record.id} started before the last stop (${record.startedAt}, '
        'in ${record.workspace}): ${record.command}. No longer attached '
        '(pid may not exist). $state Do not automatically rerun the command.');
  }

  Future<ToolResult> inspect(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    final id = requiredString(input, 'job_id');
    final job = _jobs[id];
    final action = input['action'] ?? 'status';
    final limit = outputLimitFrom(input,
        fallback: control?.maxOutputChars ?? defaultOutputChars);
    if (action == 'output') return _readOutput(id, job, input, limit);
    final record = _records.where((r) => r.id == id).firstOrNull;
    if (job == null) {
      if (record != null && record.exited) {
        final retained = _outputHistory[id]?.$2 ?? loadRetainedOutput?.call(id);
        final output = retained == null
            ? 'No retained output is available.'
            : 'Use action="output" with job_id="$id" to read retained output.';
        return ToolResult(
            'Job $id exited with code ${record.exitCode} at ${record.exitedAt} '
            '(started ${record.startedAt} in ${record.workspace}): '
            '${record.command}. $output');
      }
      return ToolResult.error(
          'No live job $id in this session. Do not automatically rerun the command.');
    }
    if (job.restored) {
      return _describeRestored(record ?? JobRecord(
          id: id, command: '?', pid: job.pid ?? 0, startedAt: '?',
          workspace: '?', seq: 0));
    }
    switch (action) {
      case 'cancel':
        job.stop();
        return processOutcomeResult(_referenced(await job.done, id),
            maxOutputChars: limit);
      case 'wait':
        final ms = optionalInt(input, 'wait_ms');
        if (ms != null && ms < 0)
          return ToolResult.error('wait_ms must be nonnegative');
        return processOutcomeResult(
            _referenced(
                await _wait(job, control,
                    duration: ms == null ? null : Duration(milliseconds: ms)),
                id),
            maxOutputChars: limit);
      case 'status':
        return processOutcomeResult(
            _referenced(job.outcome ?? CommandRunning(id, job.output), id),
            maxOutputChars: limit);
      default:
        return ToolResult.error(
            'action must be status, wait, cancel or output');
    }
  }

  RunOutcome _referenced(RunOutcome outcome, String id) =>
      outcome is CommandCompleted
          ? CommandCompleted(
              exitCode: outcome.exitCode,
              stdout: outcome.stdout,
              stderr: outcome.stderr,
              note: outcome.note,
              cancelled: outcome.cancelled,
              timedOut: outcome.timedOut,
              outputReference: id,
            )
          : outcome;

  ToolResult _readOutput(
      String id, _Job? job, Map<String, dynamic> input, int limit) {
    final completed =
        _outputHistory[id]?.$2 ?? job?.outcome ?? loadRetainedOutput?.call(id);
    final stream = input['stream'] ?? 'stdout';
    if (stream != 'stdout' && stream != 'stderr') {
      return ToolResult.error('stream must be stdout or stderr');
    }
    final String output;
    var running = false;
    if (completed is CommandCompleted) {
      output = stream == 'stdout' ? completed.stdout : completed.stderr;
    } else if (job != null && !job.restored && job.outcome == null) {
      output = job.output;
      running = true;
    } else {
      return ToolResult.error('No retained output for $id in this session.');
    }
    final offset = input['offset'] ?? 0;
    if (offset is! int || offset < 0 || offset > output.length) {
      return ToolResult.error('offset must be between 0 and ${output.length}');
    }
    final prefix = running
        ? 'Live combined stdout/stderr tail; offsets may shift before exit.\n'
        : '';
    // The cursor continues to count UTF-16 code units. Reserve space for the
    // cursor itself and never cut a multibyte character out of the page.
    var end = offset;
    var bytes = utf8.encode(prefix).length;
    for (final rune in output.substring(offset).runes) {
      final length = rune <= 0x7f
          ? 1
          : rune <= 0x7ff
              ? 2
              : rune <= 0xffff
                  ? 3
                  : 4;
      if (bytes + length > limit - 32) break;
      bytes += length;
      end += rune > 0xffff ? 2 : 1;
    }
    final next = end < output.length ? '\n… (next offset: $end)' : '';
    return ToolResult('$prefix${output.substring(offset, end)}$next');
  }

  Future<void> close() async {
    _closed = true;
    _closing = true;
    for (final job in _jobs.values) {
      job.stop();
    }
    // A restored job has no `done`: its process belongs to a previous
    // run and is described, never awaited.
    await Future.wait([for (final job in _jobs.values) if (!job.restored) job.done]);
    _jobs.clear();
    _outputHistory.clear();
  }
}

final class ProcessJobTool implements Tool {
  ProcessJobTool(this.jobs);
  final ProcessJobs jobs;
  @override
  ToolSchema get schema => const ToolSchema(
          describe: describeProcess,
          name: 'process',
          description:
              'Inspect, wait for, or cancel a background process job from bash/exec. '
              'Use action output with stream and offset to page retained output from a truncated result. Oversized completed output can also be retained in the session log. '
              'Waiting yields immediately when new user input arrives. Jobs belong to this session; after a restart the tool reports what became of a job that was running (started before the last stop, whether its pid still lives) but cannot re-attach to it.',
          inputSchema: {
            'type': 'object',
            'properties': {
              'job_id': {'type': 'string'},
              'action': {
                'type': 'string',
                'enum': ['status', 'wait', 'cancel', 'output']
              },
              'wait_ms': {'type': 'integer', 'minimum': 0},
              'stream': {
                'type': 'string',
                'enum': ['stdout', 'stderr']
              },
              'offset': {'type': 'integer', 'minimum': 0},
              'max_output_chars': {
                'type': 'integer',
                'minimum': 1000,
                'maximum': 64000
              },
            },
            'required': ['job_id']
          });
  @override
  Future<ToolResult> execute(Map<String, dynamic> input,
      {ProcessControl? control}) async {
    try {
      return await jobs.inspect(input, control: control);
    } on ToolValidationException catch (e) {
      return ToolResult.error(e.message);
    }
  }
}

/// Decode the records a state snapshot carries, skipping what this
/// reader does not know.
List<JobRecord> jobRecordsFrom(Object? value) {
  if (value is! Map) return const [];
  final jobs = value['jobs'];
  if (jobs is! List) return const [];
  return [
    for (final job in jobs)
      if (JobRecord.fromJson(job) case final record?) record,
  ];
}

/// The state snapshot's value for [records].
Map<String, Object?> jobRecordsValue(List<JobRecord> records) => {
      'jobs': [for (final record in records) record.toJson()],
    };
