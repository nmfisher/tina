import 'package:tina_settings/tina_settings.dart';

/// The per-turn budget in model calls: a turn that has made this many
/// requests without completing gets one fixed notice at its next
/// model-call boundary — wrap up, or say what blocks. The ceiling that
/// ends the turn as a failure sits at three times this number. 0 turns
/// the whole policy off (the step limit's `0` rule).
///
/// Why calls and not wall time: a call count is the same on every
/// machine and for every model, so the default means the same thing in
/// a test, on a laptop and in CI, and a healthy turn that spends its
/// time in one long build is never mistaken for a runaway — elapsed
/// time is reported in the failure diagnostic, not counted.
final turnPolicyBudgetSetting = SettingDefinition<int>(
    id: 'tina/turn-policy/model_calls_per_turn',
    label: 'Model calls per turn before a notice',
    description:
        'A turn that has made this many model calls without completing '
        'gets one fixed notice at its next model-call boundary: wrap up, '
        'or state what is blocking. A turn still running at three times '
        'this number is ended as a failure with a diagnostic. '
        '0 turns the turn policy off.',
    defaultValue: defaultTurnPolicyBudgetCalls,
    kind: SettingKind.integer,
    minimum: 0,
    applyAt: ApplyAt.nextRequest);

/// The second, final notice — at twice the budget, before the ceiling.
/// Off by default: one notice, then the ceiling.
final turnPolicySecondNudgeSetting = SettingDefinition<bool>(
    id: 'tina/turn-policy/second_nudge',
    label: 'Send a second notice',
    description:
        'Send a second and final notice at twice the budget, before the '
        'ceiling at three times it ends the turn. Off: one notice, then '
        'the ceiling. A third notice is never sent.',
    defaultValue: false,
    kind: SettingKind.toggle,
    applyAt: ApplyAt.nextRequest);

/// The aggressive variant: no notices, the turn fails at the budget.
final turnPolicyAggressiveSetting = SettingDefinition<bool>(
    id: 'tina/turn-policy/aggressive',
    label: 'End the turn at the budget, no notices',
    description:
        'Skip the notices: a turn still running at the budget is ended '
        'as a failure right there, instead of at three times it. Lower '
        'the budget to taste. Off by default.',
    defaultValue: false,
    kind: SettingKind.toggle,
    applyAt: ApplyAt.nextRequest);

/// The default budget: generous enough that a healthy long turn never
/// sees a notice — a turn of sixty tool-looping rounds is hours of work
/// — and the ceiling at 180 rounds is a runaway by any measure.
const defaultTurnPolicyBudgetCalls = 60;

/// The ceiling, in multiples of the budget.
const turnPolicyCeilingMultiple = 3;

/// A budget as read from settings: a non-negative integer, else the
/// config is refused (fail-closed, before any request, like the step
/// limit's).
int validateTurnPolicyBudget(Object? value) {
  if (value is! int || value < 0) {
    throw const FormatException(
        'Turn policy budget must be a non-negative integer (0 turns the '
        'policy off).');
  }
  return value;
}
