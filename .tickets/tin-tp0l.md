---
id: tin-tp0l
status: open
deps: []
links: [harness-complaints-triage, tin-ctxf, tin-3mpt, tin-hobs]
created: 2026-12-19T15:30:00Z
type: feature
priority: 1
assignee: tina
tags: [turn-policy, headless, goals, steering, wasm, compaction]
---
# Turn policy: a bounded self-nudge and a loud end at the ceiling (triage 1+12); wasm engine mounts compaction

The last major triage chunk (`harness-complaints-triage.md` items 1 and
12) plus the follow-up `tin-ctxf` recorded: a turn could loop in tool
calls for hours with nothing between "watch forever" and "kill the run",
and compaction was mounted natively but not in the wasm engine. Branch
`asb/turn-policy` from main `29d9c96d` (v0.10.38 + #131). Two commits
(`723f65f1`, `8512a5fd`) and this ticket, nothing pushed. Brief:
`/tmp/turn_policy_brief.md`.

**The design in one sentence:** tina nudges itself once, at a model-call
boundary, with a fixed message the request carries like any user input —
and if the turn keeps running past a final ceiling it ends as a failure
that says what happened, never a silent truncation and never an infinite
loop.

## Commits, each standing alone

| sha | what |
| --- | --- |
| `723f65f1` | **Feature A** — engine: `requestStop(failure: true)` ends the turn on `StopReason.error` with the stop's detail, `StopRequest.failure` on the wire. New plugin `tina/turn-policy` (default on): a notice at the budget, a second behind a setting, a failure at three times the budget, the aggressive variant, steering preempts. Goals: one "act now" continuation on a first consecutive empty turn (item 1). Catalog, TUI Limits, CI job, repository policy, README |
| `8512a5fd` | **Feature B** — the wasm registry carries `tina/auto-compact` (a portable definition file both roots' baselines name); what the mount exposed and the fixes: compaction runs before the context projection and leaves a projection-served view alone; a projection-owned view is compacted once per session, then the plugin stands down |

## Decisions surfaced

- **The ceiling is on by default.** The triage's "must not break" list
  said 12's nudge must not become a cap by accident; the brief said
  "never an infinite loop" and "headless gets the same policy — precisely
  the runaway case". I read the brief as the later word: a turn that
  ignores one notice ends at three times the budget, loudly, with the
  diagnostic and the knob names, resumable by the next message; `0`
  removes it. If the ceiling should instead follow `second_nudge` (one
  notice, then nothing until the operator acts), it is one line in
  `TurnPolicyPlugin.beforeModelCall` — gate the ceiling on
  `_secondNudge || _aggressive` — and the triage bullet is amended to
  say so either way.
- **Calls, not time.** Argued in the plugin's settings doc; the default
  (60) is chosen so a healthy long turn never meets it.
- **`requestTail`, not `offerInput`.** The brief's "appended as a
  user-role input at that boundary" is realized as the engine's boundary
  notice, because a queued input would end the turn and reset the budget
  — the opposite of a bound. The cost: the notice is not a transcript
  message; what it said lives in the failure diagnostic.
- **A new engine flag rather than a thrown hook.** Ending a turn as an
  error from a plugin was possible only by throwing (a recorded hook
  failure — a crash shape, wrong for a policy decision) or `requestStop`
  (a cancellation, which the goal loop reads as the operator's doing).
  `failure: true` keeps the stop's attribution and makes the reason say
  what happened.
- **The wasm mount is real, and limited by the context projection's own
  contract** — one compaction per session, then the typed failure. The
  alternative was not mounting (the brief's fallback) or pausing it
  natively-style (`canCompact` false, a fake mount). Stated in the
  definition's description, the registry comment and here.

## The knobs (Settings → Limits, next request)

| id | label | kind | default |
| --- | --- | --- | --- |
| `tina/turn-policy/model_calls_per_turn` | Model calls per turn before a notice | integer, min 0 | **60** |
| `tina/turn-policy/second_nudge` | Send a second notice | toggle | off |
| `tina/turn-policy/aggressive` | End the turn at the budget, no notices | toggle | off |

- The budget counts **model calls in the turn**, not wall time: a count
  means the same on every machine and for every model (a test, a laptop,
  CI), and a healthy turn spending an hour in one build is never mistaken
  for a runaway. Time spent is in the failure diagnostic, not counted.
  The step limit's counter is the precedent (rounds, not minutes).
- Default 60 is the conservative side: a turn of sixty tool-looping
  rounds is hours of work, so a healthy long turn never sees a notice;
  the ceiling at 180 rounds is a runaway by any measure. `0` turns the
  policy off (the step limit's `0` rule); an invalid value fails the turn
  before any request, like the step limit's.
- The schedule, in calls made: notice at `B`; second notice at `2B` when
  enabled; the turn ends at `3B` (aggressive: ends at `B`, no notices). A
  third notice is impossible.

## The mechanism

- **Boundary only.** The plugin acts in `beforeModelCall` (order -400) and
  nowhere else mid-turn: a tool in flight finishes and its result is
  recorded; the notice goes out with the next request, after the history
  and the tool results. It never interrupts a tool (the step limit and
  steering's `stop:` do the same).
- **The notice is the engine's own seam.** `c.requestTail` — the one
  `plugin.dart` documents for a boundary notice, the context budget's
  reminders already use — not `offerInput`: a queued input ends the turn
  ("continuing with new input") and runs the notice as a new turn, which
  would reset the budget and make "once per turn" and the ceiling
  meaningless. The notice is a user-role message in one request, counted
  by the context and compaction estimators like any user input and
  foldable by compaction; it is not written to the transcript (what every
  notice said is in the failure diagnostic). Fixed text, with the counts.
- **The failure.** `requestStop('turn_policy', detail: …, failure: true)`
  → the turn ends `StopReason.error`; `turn_ended` carries `reason:
  error`, `stop: {plugin_id: "tina/turn-policy", code: "turn_policy",
  failure: true}` and the detail: "ended by turn policy: the turn made 180
  model calls over 3h 12m without completing (budget 60, ceiling 180); one
  notice was sent: "…" … every call is in the session log, nothing was
  truncated. Send another message to continue from here, raise the budget
  (…), or set it to 0 to turn the policy off." The status file shows it
  as `last_error`, the `--pipes` stream emits `error`, a goal run ends
  `goal/turn-failed` (exit 69). A new engine flag was needed because
  `requestStop` only ever produced `cancelled` — and every reader (status
  view, event stream, goal loop) tells a failure from a cancellation by
  the reason.
- **Same policy everywhere native**: the TUI, `--yolo`, headless — the
  plugin is in `defaultPluginIds`; a config with an explicit
  `[plugins] enabled = […]` list must name `tina/turn-policy`. Each
  session has its own instance; a resumed session starts a fresh budget on
  its next input. Subagents do **not** inherit it (their own plugin set).

## Precedence, in order

1. A stop already requested at the boundary by an earlier plugin
   (steering's `stop:`, the step limit) → the turn ends as that plugin's
   stop; the policy does nothing.
2. A steer — any input — queued at the boundary (steering's `steer:`,
   order -500, runs first) → the loop ends the turn right after the phase
   and the request under construction is never sent: the policy counts no
   call and spends no notice. The steered turn is a new turn with a fresh
   budget: the human intervened.
3. Otherwise the schedule above.
4. The context policies (compaction's guard) are independent — one is a
   size, the other a count.

## Item 1 — the empty turn, in the goal loop

`runToGoal`: a complete turn with no reply text and no tool result
(`isEmptyTurn`) is a stall. The first of two consecutive stalls sends one
explicit continuation — `emptyTurnContinuation`: "You produced no output
and ran no tool on the last turn. Act now: take the next step toward the
goal and run it, or state exactly what blocks you." — as the next input,
in the log like any other, and the judge's verdict for the empty turn is
left unread (it saw nothing). The second consecutive stall is judged like
any other turn and the verdict decides; a non-empty turn resets the
count. #127 already retries and fails a truly empty provider completion
loudly; this is the loop's backstop for a turn that simply did nothing.

## Feature B — the wasm mount, and what it taught

Mounted for real: `tina_wasm/lib/src/compaction_definition.dart` is the
definition the registry imports (the same plugin, the same two settings),
both wasm roots' baselines (`bin/engine.dart`, `bin/tui.dart`) name it.
Available in wasm: the window seam (`currentContextWindow` — the wasm
roots start the same `SessionAssembly`), the summarizer (the session's own
provider over `tina:http`; `tina_compaction` is `dart:async` +
`tina_settings`), the settings (the preloaded backend). The definition
lives in its own file because `engine_registry.dart` reaches
`wasm_components` and loads under dart2wasm only — a VM test can build
the very definition the registry mounts.

Two things the mount exposed, which native never meets because
`canCompact` is false while agent-managed context is active:

- **Order.** Every wasm session mounts `tina/dynamic-context`, whose
  `MessageProjection` owns the request's view. Compaction (900) ran after
  it (800): the projection served the splice and compaction then
  overwrote `c.messages` with the **core** derive — the uncompacted
  history. Compaction now runs at 700; `loop.compact` returns whether a
  projection served; when one did the plugin leaves the view to the
  projection, whose `beforeModelCall` rebuilds the request from its
  refreshed view. The contract is documented: a projection that serves
  boundary compactions runs after the plugin.
- **One splice per session.** The projection's contract is
  accept-or-throw, and its view diverges from the derive after one
  splice: a second is refused, and the between-turns trigger would re-fire
  on the raw derive at every turn end — a wasted summary request, then a
  hook failure. After a served splice the plugin stands down for the
  session (both triggers; `/compact` says why). A request that still
  cannot fit gets the policy guard's typed failure — the fallback
  `tin-ctxf` shipped. The definition's description says so.

Not mounted in wasm: the turn policy (pure Dart — the registry definition
and a baseline entry are all it takes; a follow-up) and steering
(`dart:io`; `tin-hobs`'s follow-up).

## Tests

| Suite | Result |
| --- | --- |
| `tina_turn_policy` `turn_policy_test` (12, new) | settings; a short turn untouched; the notice after the budget, tool finished first, after the tool results, one request long, nothing in the transcript; once per turn and a fresh budget per turn; the ceiling's diagnostic (calls, 1h 00m, the notice, attributed, `failure: true`, recorded, the seventh request never sent); the second notice; aggressive; 0 is off; invalid fails before any request; **steering preempts** (a queued steer ends the turn uncounted, no notice spent, the steered turn at zero; a stop by an earlier plugin likewise); durations |
| `tina_engine_2` `policy_hooks_test` (+1) | a stop marked as failure: one request sent, its tool paired, the turn `error` with the detail, `stop` with `failure: true`, replayed; the legacy shape reads as a plain stop |
| `tina_goals` `operations_test` (+2) | an empty turn gets the continuation before any verdict is read (a `VERDICT: unclear` that would end the run is unread; the next turn is judged → achieved); two empty turns → judged, one continuation, no third turn |
| `apps/tina_cli` `turn_policy_test` (4, new) | the real assembly: on by default, three settings in the catalog, the plugin on the host; a session budget of 2 ends a tool-looping turn with the diagnostic and the notice in request 3; a written 0 runs to completion; an explicit enabled list |
| `tina_compaction` `compaction_overflow_test` (+1) | a projection that serves the splice keeps the request on its view (order contract; no `CompactedEntry`; compacted, under the window); then the stand-down: no second summary request, no hook failure |
| `tina_wasm` `engine_registry_compaction_test` (4, new, VM) | the definition and its settings, live, order < 800; the registry and both baselines name it; the boundary compaction from the registry's definition with the window seam; the context-mounted shape: served through the projection (one snapshot, no `CompactedEntry`, compacted), then the stand-down, `/compact` explains |
| `tool/repository` (65) | architecture policy and exact baseline (the portable file's sanctioned reuse of the app's session-context seam, A09); CI selection: every owned package gated |
| full suites | engine 122, host 108, goals 29, compaction 42, step_limit 12, turn_policy 12, tui 69, `tina_wasm` **77** (`--exclude-tags wasm-runtime`, as CI; 73 + the 4 new), `tool/repository` 65, `tina_cli` **646 passed / 5 skipped / 2 failed** — both `restart_terminal_test` ("default backend, ANSI fallback…", "full restarted Tina…"), the TUI-needs-a-terminal failures an untouched checkout shows on this box |

## CI must confirm

- The new `tina_turn_policy` job runs and is selected by the `changes`
  job on paths under `packages/plugins/tina_turn_policy` (the repository
  policy lists it; the selection test pins the gating).
- `tina_wasm`: analyze + `dart test --exclude-tags wasm-runtime` with the
  nine new baseline entries; the dart2wasm build boots both roots — the
  baselines are validated against the registry at startup, so a missing
  definition would fail the boot, not a test.
- `tool/repository`: the architecture check with the new edges.
- **Live, headless**: `tina run --goal …` on a tool-looping task with
  `model_calls_per_turn` set low (say 5): the sixth request carries the
  notice; at 15 the run ends `goal/turn-failed` (69) with "ended by turn
  policy" in `<store>.status` `last_error` and the `error` event; with a
  `steer:` written at the budget boundary the steer wins and the steered
  turn starts at zero; under `--yolo` the same.
- **TUI**: Settings → Limits shows the three settings; a turn ended by the
  policy shows the diagnostic where a failed turn does.
- **Wasm**: `--engine wasm` on a small-window model: the first overflow
  compacts at the boundary (one summary request, the transcript carries
  the working-context snapshot); a second overflow fails with the typed
  `context_overflow` diagnostic, nothing wasted.
- Known env: `restart_terminal_test` (TUI-needs-a-terminal; both of its
  tests on the final full run) on this box; `headless_status_test`
  flaked once under full-suite load (the spawned process's sqlite
  asset), green alone and on the final full run.

## Follow-ups (not in these commits)

- **Turn policy in wasm**: the plugin is pure Dart; mount the definition
  in `engine_registry.dart` (+ a baseline entry) so `--engine wasm`
  sessions get the same bound.
- **Runaway subagents**: children assemble their own plugin set and do
  not inherit the policy (`plugin_catalog.dart` `childPlugins`); a
  looping child is still unbounded.
- **The context projection could accept repeated splices** (a position
  mapping through the splices it served), which would lift the
  one-compaction-per-session rule in wasm and let the between-turns
  trigger stay armed there.
- **A live view of the notice**: today the notices are request-only and
  the diagnostic carries what they said; an operator watching `--pipes`
  sees nothing until the ceiling. A log entry (or a `turn_policy` event)
  would show the nudge when it fires.
- **The goal loop's judge still fires on an empty turn** (off-completion,
  before the loop sees the stall); its verdict is unread for the first
  stall. A log scan in `mountOn` could skip the call.
- **`engine_registry_admin_test` never runs in CI**: it is tagged
  `wasm-runtime`, CI's `tina_wasm` job excludes that tag, and no workflow
  includes it. Found while placing the compaction test; left as is.
- `tin-ctxf`'s own follow-ups stand (chunked summarization within one
  oversized message; a configured model's default window).
