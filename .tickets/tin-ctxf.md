---
id: tin-ctxf
status: open
deps: []
links: [tin-hobs, tin-3mpt]
created: 2026-12-18T14:40:00Z
type: bug
priority: 1
assignee: tina
tags: [llm, context, compaction, overflow, headless, policy]
---
# Context overflow: fail loudly with what to do, and act before the ceiling

From tonight: a thermion session died with `HTTP 400: Prompt 1232371 >
1048576 maximum context length` — and "continue" could never work; the
session was permanently full. Another headless session degraded for turns
before that. Branch `asb/context-overflow` from main `a2bfa1f0` (v0.10.38 +
#130). Two commits (`27c43fff`, `9f5d9d11`) and this ticket, nothing pushed.
Brief: `/tmp/context_overflow_brief.md`.

## What the code did

- The 400 reached the user as the server's sentence alone. Nothing typed
  it: the policy treated it as terminal only because a 400 is not
  `retryable` (`provider_policy.dart` terminal check), never failed over,
  never said why, never said what to do.
- **Compaction never ran inside a turn.** `CompactionPlugin` triggers at
  `onTurnEnd` only (`compaction.dart` `onTurnEnd`, estimate ≥ 80% of the
  window, window-derived through `readContextWindow`), and `loop.compact`
  refused mid-turn outright. A tool-looping turn grows with every round;
  if it crosses the window before it ends, the next request dies — the
  thermion shape: the turn never ended, so no turn-end trigger ever saw it.
- **Mount**: `tina/auto-compact` is in `defaultPluginIds`, so a native
  headless run has it unless its config's explicit `[plugins] enabled`
  list omits it. **The wasm engine registry does not carry it at all**
  (`engine_registry.dart`: providers, persistence, system instruction,
  mode, … — no compaction): every `--engine wasm` run had no compaction,
  only the provider's 400.
- What tina knows: the descriptor's `contextWindow` per model
  (`descriptorByIdFor(...).models[wire].contextWindow`, the models.dev-
  corrected catalogue where it knows the provider, else the config's
  value — a configured model without one says 131072 by default,
  `provider_config.dart:108`), read live by the compaction plugin; and the
  request's estimated size — two estimators, the policy's (UTF-8 bytes of
  the request JSON / 4) and the plugin's (chars / 4 of system + messages).

## Commit 1 — `27c43fff`: the typed failure

- `tina_core` `stream.dart`: `contextOverflowIn(text)` reads the server's
  own words — `context_length_exceeded`, "maximum context length",
  "prompt is too long", "exceeds the maximum/context limit", "too many
  tokens" — with the numbers when given (`N > M`, "maximum context length
  is M … requested N", "exceeds the maximum limit of M"). Output-limit
  diagnoses never match. `contextOverflowMessage`: the session's context
  is full, N tokens against a window of M, no request can succeed and
  continuing cannot work — start a new session and carry the task over,
  or enable compaction — with the raw provider text kept in brackets.
- `tina_llm` `http_error.dart`: one `httpStreamError` for the three wires
  (their three hand-rolled blocks become calls). An overflow is
  `providerCode: 'context_overflow'`, `requiresUserAction: true` — terminal
  in every policy path by construction (no failover, no 429 loop, no shared
  recovery, no empty-completion budget). Classified on the whole body too,
  so a plain-text gateway is typed.
- Surfaced for free: `turn_ended.detail` (the `error` event, the status
  file's `last_error`), the TUI's notice (a failed turn's detail), the
  headless result's detail.

## Commit 2 — `9f5d9d11`: act before the ceiling

- **At the boundary** (`compaction.dart` `beforeModelCall`): when the
  request as the context holds it projects past the window
  (`estimateInputTokens(promptSections, messages + requestTail)` > the live
  window), compact NOW and hand the request the spliced view
  (`c.messages = derive().messages`). `loop.compact` accepts the
  `beforeModelCall` phase as a boundary (`loop.dart` `_atModelCallBoundary`):
  every tool pair closed, the request not yet built — as settled as between
  turns; anywhere else mid-turn it is still refused.
- **The summary must fit too** (`_fitSummaryBudget`, both the automatic
  paths and `/compact`): a summary request carries the history it
  summarizes, so a history already past the window could never be
  summarized whole — it would be refused exactly like the request it is
  meant to rescue. The summary request now carries at most 80% of the
  window in history ([`compactionSummaryBudgetFraction`] =
  [`compactionWindowTriggerFraction`]): the oldest portion that fits is
  summarized, the rest stays verbatim, and the next boundary or turn end
  compacts another portion — progressively, which is what the real
  assembly showed on the first run (the wiring tests' stub provider had
  been accepting 200K-token summary requests against a 131K window).
- **The knob**: `tina/auto-compact/compact_on_overflow` ("Compact before the
  context overflows", toggle, default on, next request). The boundary path
  stands down when: the knob is off; automatic compaction is disabled
  outright (a threshold of 0 — the user asked for none, and gets the loud
  failure instead); another context policy has the floor (`canCompact`,
  the agent-managed context file); the window is unknown (nothing to
  project against); or there is nothing to summarize.
- **The last line** (`provider_policy.dart`, pre-request): with
  `contextWindowOf(model)` from `configuredPolicy` (the same live
  descriptor resolution the plugin uses, keyed on the resolved reference),
  a request whose estimate exceeds the window is refused BEFORE any
  round-trip — the same typed message, marked "projected … nothing was
  sent". With compaction mounted the plugin gets there first; this guard
  sees what nothing could shrink, and it is the only protection where the
  plugin is not mounted (the wasm engine).

## What compaction does and does not do

- Does: at a turn's end above 80% of the window, at a model-call boundary
  when the next request would not fit, and on `/compact` — one summary
  request per firing, the old half (or the oldest portion of it that fits
  the window) replaced by it, the newest ~10% kept (floored at 15 000
  tokens); repeated firings bring an over-full session back under its
  window portion by portion.
- Does not, and the ticket says so plainly: (a) summarize a single message
  larger than 80% of the window — it is attempted anyway and the policy
  refuses it before any round-trip, so a session of such messages cannot
  be compacted back (the thermion shape would need chunked summarization
  within a message); (b) run at all in the wasm engine; (c) project
  against a window the descriptors do not know.

## Tests

| Suite | Result |
| --- | --- |
| `tina_core` `context_overflow_test` (3) | the shapes with numbers; non-matches incl. output limits; the message with / without numbers / as a projection |
| `tina_llm` `http_error_test` (5) | typed 400 with raw text kept; OpenAI code form + plain-text body; 429/401/other 400 unchanged; the OpenAI-compatible and Anthropic wires typing what they receive |
| `tina_providers` `context_overflow_test` (4) | a typed 400 emitted once, no failover, no notices; a request projected past the window refused with no round-trip; normal sizes and an unknown window untouched; the window follows the model |
| `tina_compaction` `compaction_overflow_test` (6) | projected overflow → compacted at the boundary (the oldest four of seven exchanges, within the budget), the request goes out compacted under the window, the turn completes; under the window nothing; off / paused / threshold 0 / unknown window → stands down, the request goes out as it stood; a failed summary leaves the request as it stands; the budget rule; the setting |
| `tina_compaction` `compaction_window_test` (+0, 1 updated) | the /model-switch test now pins the progressive behavior: a boundary compaction of the fitting portion, then the turn-end compaction |
| `apps/tina_cli` `compaction_window_wiring_test` (9, 2 updated) | through the real assembly: the switch to a small window compacts at the boundary and again at turn end; a written 0 disables both automatic paths and `/compact` still works — now against the policy's guard, which refuses an oversized summary request like any other |
| `tina_engine_2` `loop_log_test` (+1) | a plugin may compact at the boundary and the request carries the splice; from `onPrompt` it is refused |
| `tina_cli` `context_overflow_test` (2) | the TUI transcript carries the instruction, numbers and raw text; the headless `error` event carries the diagnostic |
| full suites | core 36, llm 83, providers 99, engine 121, compaction 41, host 108, persistence 91, goals 27, subagents 27, `tina_cli` **643 passed / 5 skipped / 1 failed** — `restart_terminal_test` "default backend, ANSI fallback…", the TUI-needs-a-terminal failure an untouched checkout shows on this box |

## CI must confirm

- Live, against a model with a small window (or a configured
  `context_window` set low): a tool-looping turn that would cross the window
  compacts at the boundary — the transcript shows one summary request and the
  turn completes; with the knob off, the request fails before any
  round-trip with "projected … nothing was sent"; with the plugin omitted
  from the enabled list, the same.
- Live overflow on thermion (or any vLLM-shaped server): the 400 arrives
  typed — the status file's `last_error` and the `error` event carry
  "The session's context is full", the numbers, and the raw text.
- The wasm engine: the policy's guard types the 400 there; note that
  compaction is not mounted in that composition (follow-up).

## Follow-ups (not in these commits)

- Mount `tina/auto-compact` in the wasm engine registry (or decide the
  wasm engine compacts never, and say so in the README).
- Chunked summarization WITHIN a message: a single message over 80% of
  the window cannot be summarized; the thermion shape (many tool rounds,
  each a separate message) is already covered portion by portion.
- A configured model's default window of 131072 when the config names
  none: for a 1M-window model served by a custom provider, that both
  under-reports the window and (at 80%) triggers compaction early. The
  models.dev catalogue corrects it only where it knows the provider.
