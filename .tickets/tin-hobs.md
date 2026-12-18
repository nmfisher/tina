---
id: tin-hobs
status: open
deps: []
links: [harness-complaints-triage]
created: 2026-12-18T12:30:00Z
type: feature
priority: 1
assignee: tina
tags: [headless, observability, steering, status, pipes, events, log]
---
# Headless observability and steering: the log is the truth, everything else is a view

The big one from the 11-complaint triage (`harness-complaints-triage.md`,
items 2, 3, 4 — now marked done there with file:line): Nick stops and
resumes headless runs constantly, and when a run died mid-task he could not
see what it did, could not redirect it, and the event views drifted from
reality. Branch `asb/headless-observability` from main `5211b90c`
(v0.10.38). Nothing pushed. Brief: `/tmp/headless_observability_brief.md`.

**The design in one sentence:** the sequential tool/event log is the single
source of truth, and every other artifact — the `--pipes` JSON event
stream, the status file — is a VIEW of it, never a second writer.

## Commits, each standing alone

| sha | what |
| --- | --- |
| `e52c7ab6` | the log records three facts it dropped at its edge: the model per turn, why a non-complete turn ended (the #127 loud-failure diagnostic), a tool result's elapsed ms — all optional, old logs read unchanged |
| `1ef79228` | **item 3**: one event schema — `SessionEventProjector`, every event on its entry's `seq`; the `events` op over pipes pages it and streams it live, filtered by `kinds`, resumable by `nextAfterSeq` |
| `276ba1a0` | the loop's `input_rewritten` names only the plugin that rewrote (a quirk found while projecting a steered turn) |
| `d0313f95` | **item 2**: steering from `<store>.steer`, read once at every boundary and consumed — `steer:` becomes the next input, `stop:` ends the turn at the boundary, attributed and logged |
| `881df34c` | **item 4**: `<store>.status` is a compact view of the log while the run lives (phase, model, spend, last tool, last error, steer pending), change-gated, atomic, serialized; the exit record lands in the same file |

The triage ticket carries the file:line map for each; this ticket is the
work's own record — what was decided, what the suites say, what CI must
confirm, what is left.

## Decisions surfaced

- **Steering is a plugin at the loop's existing boundaries, not a CLI
  reader.** The TUI's mechanism (offerInput → "continuing with new input"
  → the queue drained as following turns inside the same send) already did
  everything; what headless lacked was a reader. Three boundary kinds, each
  read once and consumed: `onInput` (a turn's start — idle, or between a
  goal run's turns: applied to that turn's input as a logged rewrite),
  `beforeToolCall` (between calls: the not-yet-in-flight call is skipped
  with "not executed: new user input received"), `beforeModelCall` (before
  each request). `stop:` is `requestStop('steering', detail)` — the turn
  ends at the loop's next check with the reason in `turn_ended.stop`; a
  cancelled phase breaks before the tools plugin can ask for an approval
  (`loop.dart:690`), so a stop at a guard prevents the wait entirely. An
  approval already waited on is not a boundary: the file is left alone
  until the wait resolves (the test pins it). A file holding both stops
  and keeps its steers for the next turn. No timer anywhere.
- **The event schema is derived, not stored.** The same log projects to the
  same events in any process, which is what makes the seq cursor sound. The
  projection is stateful across the stream only to match results to calls
  and notice model changes. Heads, not bodies — the log stays the place for
  whole content. Without the `events` op nothing changes on the wire (the
  TUI's remote connection dispatches by a switch with no default).
- **The status file's contract changed, deliberately**: it exists from the
  run's start; a record without `exit_code` is the live view, the record
  with it is the end. #122's "a harness that sees the file has the whole
  run behind it" becomes "a harness that reads `exit_code` has". Nick's
  harness reads `exit_code` (headless_test did too), so the change is in
  the doc, not in any reader we know of.
- **One write queue for the status file.** A live refresh still in flight
  when the exit record was written shared the fixed `<path>.tmp` with it
  and the two interleaved into a half-written file — caught by the full
  suite on the first run (`headless_test` read "Unexpected character at
  line 17"). Every write now goes through one queue; the exit record is
  enqueued behind any refresh and the CLI closes the view before it.
- **`steer_pending` without polling**: a steer arriving is the one change
  the session does not announce; a directory watch on the store's
  directory, filtered to the steer file, is an event (inotify / FSEvents),
  not a tick. Where directory watching is unavailable the flag refreshes on
  the next session change.

## Verified locally

| Suite | Result |
| --- | --- |
| `tina_engine_2` | 120/120 (`log_facts_test` new, 7: the three fields, the rewrite attribution) |
| `tina_core`, `tina_host`, `tina_persistence`, `tina_goals`, `tina_compaction` | 33, 108, 91, 27, 35 — the entry changes break nothing that reads the log |
| `apps/tina_cli` | `session_events_test` 5, `pipes_events_test` 1 (real process), `steering_plugin_test` 12, `run_status_view_test` 10, `headless_status_test` 1 (real process); catalog/plugin-settings/snapshot/lifecycle/assembly-store 55; pipes suites 9; full suite — see below |
| anchors: `tina_providers` 95, `tina_llm` 78, `tina_step_limit` 12, `tina_mode` 68 | all green; `tina_wasm` analyzes clean |
| analyze | clean in every touched package |

Full `tina_cli` suite on this box: **641 passed / 5 skipped / 1 failed** —
`restart_terminal_test` "default backend, ANSI fallback…", the
TUI-needs-a-terminal failure an untouched checkout shows here. (The first
full run also caught the status-file write race and two of the new process
tests' boot windows under load; both are fixed — the windows now match the
pipes suite's own "over two minutes on a shared runner" note.)

## The anchors, and why they hold

- **Resume** = the insert-only log + `checkGaps` + unfinished-turn replay:
  the three new entry fields are optional; `SessionEntry.fromJson` reads
  old logs unchanged (`log_facts_test`), `derive()` is untouched, and the
  store's payload bytes round-trip as before (persistence 91).
- **Goal before first send** (`goals.dart`): untouched; the goal loop's
  `send` returns the steered turn's outcome because `runTurn` drains the
  queue — the loop sees a complete turn and judges it (goals 27; the live
  process test runs a goal with a steer and ends on the judge's verdict).
- **Sequential tool log**: untouched; the event projection is a view of
  that order (`session_events_test` "log order").
- **yolo / stream approval, step limit off**: untouched (mode 68,
  step_limit 12; headless and pipes suites).
- **Lease, prefix recovery, empty-completion policy, web-search gating**:
  their suites (persistence 91, providers 95, llm 78).

## CI must confirm

- The full `tina_cli` suite on the runner, including the three new
  process tests (`pipes_events_test`, `headless_status_test`, and the
  steering path inside it) — they boot a real `tina` and are given wide
  timeouts for a cold JIT under load.
- **Live, on Nick's harness**: (a) `{"op":"events","afterSeq":-1}` over
  `--pipes` against the wasm engine process — the engine runs the same
  `pipes.dart`; (b) `tina run --goal …` with `<store>.steer` written
  mid-run: the status file flips `steer_pending` within a second (Linux
  inotify; macOS FSEvents), the steer applies at the next boundary and the
  log shows `input_rewritten` by `tina/steering` or an `input_recorded`
  with `human: true`; (c) a harness that read `exit_code` from
  `<store>.status` keeps working, and one that polled for the file's
  existence must now read `exit_code` instead (the contract above).
- The wasm component compiles with the new entry fields (blocked locally
  by `dart_notcurses` as before).

## Follow-ups (not in these commits)

- **Wasm engine steering**: `engine_registry.dart` does not carry
  `tina/steering` — the native plugin reads with `dart:io`, the wasm
  store's file access is the async WASI port (`WasiToolFile`). A port
  reads at the same three boundaries (the hooks are async-capable) with
  the same `<store>.steer` format. The `events` op already rides along
  (pipes.dart is shared).
- **Approval decisions as log entries** (requested / granted / denied):
  an approval is a question decided in the tools plugin's guard and
  nothing is appended, so the schema cannot derive it and the status view
  reads the live question for `waiting-approval`. One entry per decision
  would make the log the truth for approvals too.
- **`tina status <session>`** (triage 3b): a reader command for a store
  not currently running — `liveRunStatus` is ready; it needs a store read
  path and a session argument.
- **Job output in the event file** (triage 11): the append-only event
  stream is the right home once the job manifest exists.
