# tina/turn-policy

A bounded self-nudge when a turn runs too long, and a loud end when it
keeps running. On by default; Settings → Limits edits its budgets at
session, workspace or global scope; changes take effect on the next
input turn.

A turn that has made `model_calls_per_turn` requests without completing
(default 60) gets one fixed notice at its next model-call boundary:
"wrap up — commit what works, write the remaining plan to a file, end the
turn with a summary — or state plainly what is blocking." The notice is
placed in the request as a user-role message after the history and the
tool results, the seam the context budget's reminders use; it is counted
by the context and compaction estimators like any user input, and is not
written to the transcript. A tool in flight finishes; nothing fires
mid-tool.

At most one notice per turn. `second_nudge` (off) sends a second and
final one at twice the budget. A turn still running at three times the
budget is ended as a failure: `StopReason.error`, the `turn_ended` entry
carrying `stop: {plugin_id: "tina/turn-policy", code: "turn_policy",
failure: true}` and a detail that names the counts, the time spent and
what the notices said. The status file shows it as `last_error`; the
event stream emits it as `error`; a goal run ends `goal/turn-failed`.
Nothing is truncated: every call stays in the log, and the next message
continues from there.

`aggressive` (off) skips the notices: the failure lands at the budget
itself — lower the budget to taste. `model_calls_per_turn = 0` turns the
policy off.

Steering preempts: an operator `steer:` or `stop:` at the same boundary
wins — the request that boundary was building is never sent, so the
policy counts no call and spends no notice, and the steered turn is a
new turn with a fresh budget.

The same policy runs in the TUI, under `--yolo` and headless. Each
session has its own instance and counter; a resumed session starts a
fresh budget on its next input; subagents use their separately assembled
plugin set and do not inherit it. The settings are scoped settings only
(`TurnPolicyPlugin.configured` reads them live at each turn's start);
there is no TOML `plugin_config` form.

Calls are counted, not wall time: a count means the same on every machine
and for every model, and a healthy turn that spends an hour in one build
is never mistaken for a runaway. Elapsed time is reported in the failure
diagnostic.
