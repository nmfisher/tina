/// The live status file: `<store>.status` as a compact view of the log.
///
/// While a headless run is alive the file is rewritten whenever the
/// session changes, from the log and nothing else — the log is the only
/// writer; this is one of its views — so an operator's loop can tell from
/// the file alone whether the run is alive, what it last did, and whether
/// a steer is waiting, without parsing the log. At exit the same file
/// carries the exit facts beside the last view (`RunStatus.view`).
///
/// Rules it lives by (the antigravity #1641 review, F8/F9): derived on
/// change, never per tick — the CLI refreshes it from the connection's
/// notifications, which fire when the session changes, not on a timer;
/// change-gated — a refresh whose content is identical to the last write
/// writes nothing; bounded — a fixed key set, every free-text field
/// clipped; atomic — temp file renamed onto the target, so a reader sees
/// the previous file or the whole new one.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tina_engine_2/tina_engine_2.dart';

import 'run_status.dart';
import 'steering_plugin.dart';

/// What the run is doing, from its open turn and the live question state:
/// no open turn → idle; a tool call without its result → tool (or
/// waiting-approval while an approval is pending); otherwise the model is
/// being waited on → thinking.
enum RunPhase { idle, thinking, tool, waitingApproval }

/// How much of an error diagnostic the view carries.
const statusDetailChars = 512;

/// The compact view of one run, derived from the log.
final class LiveRunStatus {
  const LiveRunStatus({
    required this.phase,
    required this.turns,
    required this.throughSeq,
    required this.steerPending,
    this.model,
    this.turn,
    this.toolInFlight,
    this.lastTool,
    this.lastError,
    this.tokens = const EntryUsage(),
    this.estimatedTokens = 0,
  });

  final RunPhase phase;

  /// Turns the log records, started and finished alike.
  final int turns;

  /// The last entry's seq: how far the log had got when this was derived.
  final int throughSeq;

  /// A steering file is waiting to be read at the next boundary.
  final bool steerPending;

  /// The model of the latest turn; null before the first turn.
  final String? model;

  /// The open turn's id, when a turn is open.
  final String? turn;

  /// The tool call(s) awaiting results, by name, when phase is tool.
  final List<String>? toolInFlight;

  /// The last completed tool result: name, is_error, elapsed_ms, exit_code.
  final Map<String, Object?>? lastTool;

  /// The last failed turn's diagnostic: turn, detail (clipped), at.
  final Map<String, Object?>? lastError;

  /// Session spend as the log records it: measured usage per attempt
  /// (usage_recorded), with a turn's own usage where no attempt recorded
  /// any — the same accounting the provider policy restores on resume.
  final EntryUsage tokens;
  final int estimatedTokens;

  Map<String, Object?> toMap() => {
        'phase': phase.name,
        'state': phase == RunPhase.idle ? 'idle' : 'running',
        if (turn != null) 'turn': turn,
        if (model != null) 'model': model,
        'turns': turns,
        'through_seq': throughSeq,
        'steer_pending': steerPending,
        if (toolInFlight != null && toolInFlight!.isNotEmpty)
          'tool_in_flight': toolInFlight,
        if (lastTool != null) 'last_tool': lastTool,
        if (lastError != null) 'last_error': lastError,
        'tokens': {
          ...tokens.toJson(),
          if (estimatedTokens > 0) 'estimated': estimatedTokens,
        },
      };

  /// The view as a `RunStatus`-shaped record for the live file: the view
  /// fields plus the session id; the exit fields arrive at exit.
  Map<String, Object?> toJson(String session) => {
        ...toMap(),
        'session': session,
        'at': DateTime.now().toUtc().toIso8601String(),
      };

  @override
  String toString() => jsonEncode(toMap());
}

/// Derives the view from the log. [approvalPending] is the one fact the
/// log cannot hold — an approval is a question pending in the session,
/// not an entry — and [steerPending] is the steering file's existence.
LiveRunStatus liveRunStatus({
  required List<SessionEntry> log,
  required bool approvalPending,
  required bool steerPending,
}) {
  // The last turn boundary decides: a turn_started with no turn_ended
  // after it is the open turn.
  TurnStartedEntry? openTurn;
  for (var i = log.length - 1; i >= 0; i--) {
    final entry = log[i];
    if (entry is TurnStartedEntry) {
      openTurn = entry;
      break;
    }
    if (entry is TurnEndedEntry) break;
  }

  String? model;
  var turns = 0, throughSeq = 0;
  var input = 0, output = 0, cacheWrite = 0, cacheRead = 0, estimated = 0;
  final recordedTurns = <String>{};
  final toolNames = <String, String>{};
  final awaiting = <String>[];
  Map<String, Object?>? lastTool;
  Map<String, Object?>? lastError;
  for (final entry in log) {
    throughSeq = entry.seq;
    switch (entry) {
      case final TurnStartedEntry started:
        turns++;
        if (started.model != null) model = started.model;
        // Only the current turn's calls can be awaiting results.
        toolNames.clear();
        awaiting.clear();
      case UsageRecordedEntry(
          :final turnId,
          :final usage,
          :final estimatedTokens,
          :final child
        ):
        if (child) break;
        recordedTurns.add(turnId);
        input += usage.inputTokens;
        output += usage.outputTokens;
        cacheWrite += usage.cacheCreationInputTokens;
        cacheRead += usage.cacheReadInputTokens;
        estimated += estimatedTokens;
      case TurnEndedEntry(:final turnId, :final usage, :final reason, :final detail, :final at):
        // A turn no attempt recorded usage for still spent its own.
        if (!recordedTurns.contains(turnId)) {
          input += usage.inputTokens;
          output += usage.outputTokens;
          cacheWrite += usage.cacheCreationInputTokens;
          cacheRead += usage.cacheReadInputTokens;
        }
        if (reason == TurnStopReason.error) {
          lastError = {
            'turn': turnId,
            'detail': _clip(detail ?? 'the turn ended in error'),
            if (at.isNotEmpty) 'at': at,
          };
        }
      case MessageAppendedEntry(:final message):
        for (final block in message.content) {
          switch (block) {
            case ToolUseBlock(:final id, :final name):
              toolNames[id] = name;
              awaiting.add(name);
            case ToolResultBlock(
                :final toolUseId,
                :final isError,
                :final content,
                :final elapsedMs
              ):
              final name = toolNames[toolUseId];
              if (name != null) awaiting.remove(name);
              lastTool = {
                if (name != null) 'name': name,
                'is_error': isError,
                if (elapsedMs != null) 'elapsed_ms': elapsedMs,
                if (_exitCode(content) case final code?) 'exit_code': code,
              };
            default:
              break;
          }
        }
      default:
        break;
    }
  }
  var phase = RunPhase.idle;
  if (openTurn != null) {
    phase = awaiting.isEmpty
        ? RunPhase.thinking
        : (approvalPending ? RunPhase.waitingApproval : RunPhase.tool);
  }
  return LiveRunStatus(
    phase: phase,
    turns: turns,
    throughSeq: throughSeq,
    steerPending: steerPending,
    model: model,
    turn: openTurn?.turnId,
    toolInFlight: awaiting.isEmpty ? null : List.unmodifiable(awaiting),
    lastTool: lastTool == null ? null : Map.unmodifiable(lastTool),
    lastError: lastError == null ? null : Map.unmodifiable(lastError),
    tokens: EntryUsage(
        inputTokens: input,
        outputTokens: output,
        cacheCreationInputTokens: cacheWrite,
        cacheReadInputTokens: cacheRead),
    estimatedTokens: estimated,
  );
}

String _clip(String text) => text.length <= statusDetailChars
    ? text
    : '${text.substring(0, statusDetailChars - 1)}…';

final _exitLine = RegExp(r'^exit code: (-?\d+)');
int? _exitCode(String content) {
  final match = _exitLine.firstMatch(content);
  return match == null ? null : int.parse(match.group(1)!);
}

/// Writes the live view to `<store>.status` on change. One instance per
/// run; the exit-time record (`finishRun`) is written past the gate, so
/// the file's last content is always the run's end.
final class RunStatusFile {
  RunStatusFile(this.path, {this.onWriteFailure});

  final String path;
  final void Function(String message)? onWriteFailure;
  String? _last;

  /// Every write to this file goes through one queue: the live refreshes
  /// and the exit record share a fixed temp name, so two writers at once
  /// would interleave into a half-written file. The exit record enqueued
  /// behind an in-flight refresh waits for it and then wins.
  Future<void> _writes = Future.value();

  void _enqueue(Future<void> Function() write) {
    _writes = _writes.then((_) => write()).catchError((Object _) {
      // Reported inside `write`; the chain goes on.
    });
  }

  /// The view as the live file carries it.
  static Map<String, Object?> liveRecord(
          String session, LiveRunStatus view) =>
      {
        ...view.toMap(),
        'session': session,
      };

  /// Writes [record] when its content differs from the last write; `at`
  /// is stamped on write and is not part of the comparison.
  Future<void> refresh(Map<String, Object?> record) {
    final gate = jsonEncode(record);
    if (gate == _last) return Future.value();
    _last = gate;
    final done = Completer<void>();
    _enqueue(() async {
      try {
        await _writeAtomic(path, record);
      } on FileSystemException catch (e) {
        onWriteFailure?.call('cannot write the run status $path '
            '(${e.osError?.message ?? e.message})');
      } finally {
        done.complete();
      }
    });
    return done.future;
  }

  /// The exit record, always written — behind any refresh in flight, so
  /// it is the file's last content.
  Future<void> finish(RunStatus status) {
    final gate = jsonEncode(status.toMap());
    _last = gate;
    final done = Completer<void>();
    _enqueue(() async {
      try {
        await writeRunStatus(path, status);
      } on FileSystemException catch (e) {
        onWriteFailure?.call('cannot write the run status $path '
            '(${e.osError?.message ?? e.message})');
      } finally {
        done.complete();
      }
    });
    return done.future;
  }
}

Future<void> _writeAtomic(String path, Map<String, Object?> record) async {
  await File(path).parent.create(recursive: true);
  final tmp = File('$path.tmp');
  await tmp.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({...record, 'at': DateTime.now().toUtc().toIso8601String()})}\n',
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

/// The steering file path for the store a status path belongs to
/// (`<store>.status` → `<store>.steer`).
String steeringPathForStatus(String statusPath) =>
    steeringPath(statusPath.endsWith('.status')
        ? statusPath.substring(0, statusPath.length - '.status'.length)
        : statusPath);
