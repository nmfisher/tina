import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'goals.dart';

/// [SessionResult.reason] keys for the goal run and the exit code the CLI
/// gives each (BSD sysexits where one fits). A genuine verdict after the
/// work is 70 EX_SOFTWARE, whether the judge could not verify the goal or
/// the turn bound ran out while it still reported progress. Nothing judged
/// is never priced as a verdict: the judge failing is 75 EX_TEMPFAIL
/// (retry later), a turn dying mid-work is 69 EX_UNAVAILABLE, and a goal
/// that fails validation here — an API caller; the CLI's own parsing
/// answers 64 — is 65 EX_DATAERR. Cancelled keeps the CLI's 130.
const goalExitCodes = <String, int>{
  'goal/not-achieved': 70,
  'goal/max-turns': 70,
  'goal/judge-failed': 75,
  'goal/turn-failed': 69,
  'goal/invalid': 65,
};

/// Runtime entry points are independent of CLI flags and process I/O.
final goalsOperations = <String, SessionOperation>{
  'run': SessionOperation((plugin, arguments, context) async {
    final text = arguments['text'];
    final maxTurns = arguments['max_turns'];
    if (arguments.keys.any((key) => key != 'text' && key != 'max_turns') ||
        text is! String ||
        text.trim().isEmpty ||
        text.trim().length > goalMaxTextLength ||
        (maxTurns != null && (maxTurns is! int || maxTurns < 1))) {
      // Typed, not thrown: a throw reaches the caller as the exception's
      // type alone, indistinguishable from a crash.
      return const SessionResult(
          stopReason: StopReason.error,
          reason: 'goal/invalid',
          detail: 'Invalid goal or turn bound.');
    }
    // Pattern-narrowed, never cast (commit 28): absence is an error.
    if (plugin is! GoalsPlugin) {
      throw ArgumentError('goals operations require the goals plugin');
    }
    final run = await plugin.runToGoal(
      text: text,
      maxTurns: maxTurns as int?,
      cancel: context.cancellation,
      send: context.send,
      onTurn: (outcome) {
        if (context.cancelled) return;
        final reply = outcome.modelResponses.lastOrNull?.content
            .whereType<TextBlock>()
            .map((b) => b.text)
            .join();
        if (reply != null && reply.isNotEmpty) context.writeLine(reply);
        if (outcome.stopReason != StopReason.complete &&
            outcome.detail.isNotEmpty) {
          context.writeLine(outcome.detail, error: true);
        }
      },
    );
    return SessionResult(
      stopReason: switch (run.outcome) {
        GoalRunOutcome.achieved => StopReason.complete,
        GoalRunOutcome.cancelled => StopReason.cancelled,
        _ => StopReason.error,
      },
      // The verdict's own words reach the user only when a verdict was
      // reached; a failed judge or a dead turn says that instead.
      detail: run.detail,
      reason: switch (run.outcome) {
        GoalRunOutcome.achieved || GoalRunOutcome.cancelled => null,
        GoalRunOutcome.notAchieved => 'goal/not-achieved',
        GoalRunOutcome.maxTurns => 'goal/max-turns',
        GoalRunOutcome.judgeFailed => 'goal/judge-failed',
        GoalRunOutcome.turnFailed => 'goal/turn-failed',
      },
    );
  }),
};
