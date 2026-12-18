/// The turn policy: tina nudges itself, once, when a turn runs too long
/// — and ends the turn as a loud failure if it keeps running past a
/// final ceiling. Between "watch forever" and "kill the run" an operator
/// had nothing; a tool-looping turn in a headless run could go for hours.
///
/// The rule, in order:
///
/// * **The boundary.** The policy acts only at a model-call boundary
///   (`beforeModelCall`): a tool in flight finishes, its result is
///   recorded, and only then — before the next request is built — does
///   anything fire. Never mid-tool, never while a tool is in flight.
/// * **The budget.** A turn that has made `model_calls_per_turn` requests
///   without completing (default 60) gets one fixed notice, placed in
///   the request as a user-role message after the history and the tool
///   results — the same seam the context budget's reminders use
///   (`requestTail`). Fixed text, never model-generated. It counts
///   against the same budget as any user input: the context and
///   compaction estimators see it, compaction can fold it away, nothing
///   privileges it. It is not written to the log as a message: it is a
///   one-request notice, and what every notice said is in the failure
///   diagnostic when the ceiling is reached.
/// * **The bound.** At most one notice per turn by default; a setting
///   sends a second at twice the budget; a third is never possible. A
///   turn still running at three times the budget ends there, as a
///   FAILURE (`StopReason.error`, the `turn_ended` entry carrying the
///   stop attributed to this plugin with `failure: true`) — never
///   silently truncated, never an infinite loop.
/// * **The aggressive variant** (off): no notices, the failure lands at
///   the budget itself.
/// * **Steering preempts.** An operator's `steer:` or `stop:` at the
///   same boundary wins: a stop already requested, or a steer queued,
///   means the request this boundary was building is never sent, so the
///   policy neither counts the call nor spends a notice. The steered
///   turn is a new turn, with a fresh budget — the human intervened.
///
/// The same policy runs in the TUI, under `--yolo` and headless: it is
/// the headless runaway it was built for. Each session has its own
/// instance; a resumed session starts a fresh budget on its next input;
/// subagents use their separately assembled plugin set.
library;

import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_settings/tina_settings.dart' show ScopedSettings;

import 'settings.dart';

export 'settings.dart';

/// The plugin id, as the catalog and the settings name it.
const turnPolicyPluginId = 'tina/turn-policy';

/// The stop code on the wire (TurnEndedEntry.stop.code).
const turnPolicyStopCode = 'turn_policy';

/// The first notice. [budget] is the budget in calls — the count the
/// turn has just reached.
String firstNudge(int budget) =>
    'The turn has run $budget model calls without completing. Wrap up: '
    'commit what works, write the remaining plan to a file, and end the '
    'turn with a summary of what is done and what remains — or state '
    'plainly what is blocking you. This is a notice from the turn '
    'policy, not a new task.';

/// The second, final notice: [calls] is the count just reached,
/// [ceiling] where the turn is ended.
String secondNudge(int calls, int ceiling) =>
    'The turn has run $calls model calls without completing. This is the '
    'last notice before the turn policy ends the turn at $ceiling calls: '
    'end the turn now with a summary of what is done and what remains, '
    'or state plainly what is blocking you.';

/// The failure diagnostic, the #127 shape: what happened, in numbers,
/// what the notices said, and what to do.
String turnPolicyFailure({
  required int calls,
  required int budget,
  required int ceiling,
  required Duration elapsed,
  required List<String> notices,
  required bool aggressive,
}) {
  final what = notices.isEmpty
      ? 'no notice was sent (aggressive)'
      : notices.length == 1
          ? 'one notice was sent: "${notices.single}"'
          : 'two notices were sent: "${notices.first}" — then "${notices.last}"';
  return 'ended by turn policy: the turn made $calls model calls over '
      '${formatDuration(elapsed)} without completing (budget $budget, '
      'ceiling $ceiling${aggressive ? ', aggressive variant' : ''}); '
      '$what. The turn stops here instead of looping on — every call is '
      'in the session log, nothing was truncated. Send another message to '
      'continue from here, raise the budget '
      '(tina/turn-policy/model_calls_per_turn), or set it to 0 to turn '
      'the policy off.';
}

/// `2h 14m`, `14m 03s`, `42s`.
String formatDuration(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
  if (h > 0) return '${h}h ${m.toString().padLeft(2, '0')}m';
  if (m > 0) return '${m}m ${s.toString().padLeft(2, '0')}s';
  return '${s}s';
}

final class TurnPolicyPlugin extends AgentPlugin {
  TurnPolicyPlugin({
    this.id = turnPolicyPluginId,
    int budgetCalls = defaultTurnPolicyBudgetCalls,
    int Function()? readBudgetCalls,
    bool secondNudge = false,
    bool Function()? readSecondNudge,
    bool aggressive = false,
    bool Function()? readAggressive,
    DateTime Function()? now,
  })  : _readBudget = readBudgetCalls ?? (() => budgetCalls),
        _readSecondNudge = readSecondNudge ?? (() => secondNudge),
        _readAggressive = readAggressive ?? (() => aggressive),
        _now = now ?? DateTime.now;

  /// Read the policy from scoped settings at the start of each turn;
  /// null settings keep the defaults (on, 60 calls, one notice).
  factory TurnPolicyPlugin.configured({ScopedSettings? settings}) =>
      TurnPolicyPlugin(
        readBudgetCalls: () =>
            settings?.read(turnPolicyBudgetSetting).value ??
            defaultTurnPolicyBudgetCalls,
        readSecondNudge: () =>
            settings?.read(turnPolicySecondNudgeSetting).value ?? false,
        readAggressive: () =>
            settings?.read(turnPolicyAggressiveSetting).value ?? false,
      );

  @override
  final String id;

  /// After steering (-500) and the step limit (-1000) — so a stop or a
  /// queued steer at this boundary is visible and preempts — and well
  /// before the context budget (800) and compaction (900), so a notice
  /// this boundary adds is counted by both like any user input.
  @override
  int get order => -400;

  final int Function() _readBudget;
  final bool Function() _readSecondNudge;
  final bool Function() _readAggressive;
  final DateTime Function() _now;

  AgentLoop? _loop;

  @override
  void mountOn(AgentLoop loop) => _loop = loop;

  @override
  void closeSession() => _loop = null;

  /// The turn's policy, read at its start.
  int _budget = 0;
  bool _secondNudge = false;
  bool _aggressive = false;

  /// The requests this turn has been about to send, 1-based: the first
  /// boundary of a turn counts 1.
  int _calls = 0;

  /// What the notices said, in order — carried into the diagnostic.
  final _notices = <String>[];
  DateTime _startedAt = DateTime.fromMillisecondsSinceEpoch(0);

  /// The number of calls the turn had made when each notice fired, for
  /// tests and the diagnostic.
  List<int> get nudgedAt => List.unmodifiable(_nudgedAt);
  final _nudgedAt = <int>[];

  /// The budget in force this turn (0: the policy is off).
  int get budget => _budget;

  @override
  void onInput(TurnContext c) {
    _budget = validateTurnPolicyBudget(_readBudget());
    _secondNudge = _readSecondNudge();
    _aggressive = _readAggressive();
    _calls = 0;
    _notices.clear();
    _nudgedAt.clear();
    _startedAt = _now();
  }

  @override
  void beforeModelCall(TurnContext c) {
    if (_budget <= 0) return;
    // The human wins. A stop requested at this boundary (steering's
    // `stop:`, the step limit) or a steer queued here ends the turn
    // right after this phase, so the request under construction is never
    // sent: it is not a call, and no notice is spent on it.
    if (c.cancelled || c.stopRequest != null) return;
    final loop = _loop;
    if (loop != null && loop.pendingInputCount > 0) return;

    _calls++;
    final made = _calls - 1; // the calls that went out before this one
    final ceiling =
        _aggressive ? _budget : _budget * turnPolicyCeilingMultiple;
    if (_calls > ceiling) {
      c.requestStop(turnPolicyStopCode,
          detail: turnPolicyFailure(
            calls: made,
            budget: _budget,
            ceiling: ceiling,
            elapsed: _now().difference(_startedAt),
            notices: _notices,
            aggressive: _aggressive,
          ),
          failure: true);
      return;
    }
    if (_aggressive) return;
    if (made == _budget) {
      _notice(c, firstNudge(made));
      return;
    }
    if (_secondNudge && made == 2 * _budget) {
      _notice(c, secondNudge(made, ceiling));
    }
  }

  void _notice(TurnContext c, String text) {
    _notices.add(text);
    _nudgedAt.add(_calls - 1);
    c.requestTail.add(Message(
        role: Role.user, content: [TextBlock(text)], isSynthetic: true));
  }
}
