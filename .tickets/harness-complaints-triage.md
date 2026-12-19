---
id: harness-complaints-triage
status: closed
deps: []
links: []
created: 2026-12-15T00:00:00Z
type: chore
priority: 2
assignee: Nick Fisher
tags: [triage, headless, goals, process-tools, sandbox, observability]
---

# Triage: the 11 harness complaints from the 14-stop headless session

Source: Nick's list, in filing order, plus his model-side suggestion
(item 12). Code located on current `origin/main` (`7da301aa`, Release
v0.10.32) — #119 is on main (`3dc95f1d`), #118 (`asb/dart2wasm-ffi-p2`)
is not. Report only: no code changed. Sizes: S (under a day), M (2–4
days), L (a week or more, or a design decision first). Risks are to
existing behavior (resume, approvals, sandbox), not to the change itself.

One fact frames items 1–6: **on main the only headless session command is
`--goal`** (`packages/plugins/tina_goals/lib/src/cli.dart:5-52` is the
one `CliSessionCommand`; `cli.dart:102` defines headless as `command !=
null || pipes`). Everything Nick ran headless was a goal run, and its exit
code is decided in one place: `cli.dart:435-438` maps the request state —
`completed → 0`, `cancelled → 130`, `rejected → 78`, **anything else → 1**.

## Summary

| # | Complaint | Owner on main | Fix shape | Size | Risk | Interacts with |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | **done** Empty turns | `goals.dart:353-366` | detect a `complete` turn with no reply and no tool result; send one bounded "act now" continuation before judging | S | low | 5, 12 |
| 2 | **done** No steering while running | `cli.dart:400-428` (nothing reads stdin after submit); mechanism exists: `host.dart:462` `offerInput`, `loop.dart:375-377`, consumed at `908-948` | read stdin lines after the prompt and `offerInput` them; `--steer-file` polled between steps | M | med | 3, 12 |
| 3 | **done** Invisible in headless | `operations.dart:26-33` (only each turn's reply is written); `session_observation.dart` has the stream | append-only event file + `tina status <session>` | M | low | 2, 4; parity review (append-only, capped) |
| 4 | **done** Stop observable only by polling | `cli.dart:435-446` (return code only) | `<store>.status` file at exit + `--on-exit <cmd>` | S | low | 3, 5 |
| 5 | Exit code 1 ambiguous | `operations.dart:39-50` → `cli.dart:438` | distinct `StopReason`+detail per outcome → distinct sysexit codes; verdict text only for genuine verdicts | S | low | 1, 4 |
| 6 | 500-char goal limit silent | `goals/cli.dart:15-19`, `cli.dart:79-82` and `265-267` | one-line reason without the full help dump; `--goal @file` (stdin form exists: `--goal -`) | S | low | — |
| 7 | **done** Pipeline exit-code warning | not in tina's code; `bash_tool.dart:38-47` runs `/bin/sh -c` | `pipefail` in the tool shell (bash, or a `set -o pipefail` prologue where the shell has it) | S–M | med | approval parsing (`read_only_commands.dart:123,469`, `command_approval_store.dart:26`) |
| 8 | **done** Image refusal misleads | `read_tool.dart:76-81`; plumbing exists (`descriptor.dart:67,76`, `tools.dart:89,107`, providers send `ImageBlock`) | return images as `ImageBlock`s when the model has `supports_vision`; otherwise an error naming the model | M | med–high (context size) | compaction; #118's `asTypedList` remainder is unrelated |
| 9 | **done** 680 zombies | image (PID 1 is a plain `sleep`); `sandbox_layout.dart:260-261` (`--unshare-pid --die-with-parent`); `process_launcher.dart:28-41` (`setsid`) | real init in the image; optional subreaper in tina | S (image) / M (subreaper) | low / med | 10 — without bwrap nothing is in a pid namespace |
| 10 | bwrap warning spam | `os_sandbox_runner.dart:856-872` `_warnOnce` is **never called**; `describeEnvironment` (`814-824`) feeds the prompt section (`tools_plugin.dart:264,631`) | install bwrap in the image; wire `_warnOnce`; shorten the prompt sentence | S | low | 9 |
| 11 | **done** Job handles lost on resume | `process_jobs.dart:11-38` (in-memory `_jobs`); `process_launcher.dart` (`setsid`: children survive a SIGKILL of tina) | persist a job manifest (PluginStateEntry) + append-only per-job output; resume lists and re-attaches | M–L | med | parity review F4/F8 (append-only, byte cap) |
| 12 | **done** Mid-turn nudge | hook points: `TurnContext.promptSections`/`requestStop` (`loop.dart` `beforeModelCall`), `host.dart:521-534` (notices steer mid-turn), `tina_step_limit` (stops, off by default) | a time/tool-budget nudge plugin: inject a prompt section or a steering notice, then stop after a grace | M | med | 1, 2 |

## The items

### 1. Empty turns — a turn ends with no text and no tool call, exit 1

**What the code does.** `runToGoal` (`packages/plugins/tina_goals/lib/src/
goals.dart:345-366`) loops: `send(...)` a turn; `if (outcome.stopReason !=
StopReason.complete) return false;`; `if (await _pendingJudgment != true)
return false;`; continue only while the verdict is `inProgress`. An empty
model reply is a **complete** turn (`loop.dart:1125-1131`: no tool calls →
`finish(StopReason.complete, replyText)` with `replyText == ''`), so by
itself it does not end the run — the judge runs and, on `inProgress`, the
next turn is sent. Exit 1 with nothing printed therefore comes from one of
three gates, all of which return `false` → `StopReason.error` → `cli.dart:
438` → 1, with the single message "Goal was not achieved or completion could
not be verified" (`operations.dart:39-50`):

- the judge call itself failed or was unparsable — `_assess` returns false
  on `parsed == null` (`goals.dart:380-420`; a provider quota error on the
  judge lands here, which is also item 5's second half);
- `maxTurns` exhausted (the loop ends, `return false` at `366`);
- a verdict of `uncertain` (`362-364`).

The harness saw the agent produce nothing and the process exit 1; "act
now" on resume fixed it — i.e. the model had stalled and the judge (or the
turn bound) ended the run rather than pushing.

**Fix shape.** In `runToGoal`, before judging: if the turn completed with
an empty reply and no tool result in `outcome`, count a stall and send one
explicit continuation ("You produced no output and ran no tool. Act now,
or state exactly what blocks you.") before the judge runs; bound it (two
stalls → judge and let the verdict decide). Together with item 5's codes
the harness then sees `stalled` vs `not achieved` vs `judge failed`.
**S, low risk** (the loop's `send` path is unchanged; one new branch in the
goal loop). Interacts with 12 (the same "nudge" mechanism, different
trigger) and 5.

### 2. No steering while running — headless has no stdin

**What the code does.** Steering exists end to end for the TUI: `Host.
offerInput` (`host.dart:462-466`) → `loop.offerInput` (`loop.dart:375-377`,
`acceptsInput` at `370`) → consumed at the next model-call boundary
(`loop.dart:908-948`, "continuing with new input"). The headless goal path
(`cli.dart:400-428`) submits the operation and then only drains output
(`412-421`) and watches SIGINT (`425-428`); nothing reads stdin after the
prompt, so typed input sat unread.

**Fix shape.** After the submit, if stdin is still open (pipe or tty — not
the `--goal -` source), read lines and `connection`/`host.offerInput` them;
the loop already applies them between tool calls. Plus a `--steer-file
<path>` (or `<store>.steer`) that the goal loop checks between turns/steps
and truncates after reading — the form a harness can write without a pipe.
**M, medium risk**: stdin is shared with `--goal -` (`goals/cli.dart:39-52`
consumes it in `prepare`), EOF semantics must not end the run, and a steered
input that arrives mid-turn changes the turn's stop reason to `cancelled`
("continuing with new input", `loop.dart:921-948`) — the goal loop must
treat that as "continue", not "failed" (today `359` returns false on any
non-complete reason; this is the same line item 1 touches). Interacts with
3 (one "headless observability/steering" workstream) and 12.

### 3. Invisible in headless — nothing printed

**What the code does.** The goal operation writes each turn's **final reply**
(`operations.dart:26-33` → `context.writeLine`), printed by `drainOutput`;
the notice goes to stderr (`cli.dart:432-433`). Tool calls, tool results,
progress and the judge's verdict lines are not written anywhere a harness
can see — hence reading the SQLite log directly. The data exists: the loop's
`toolActivity` (`loop.dart:322`, `ToolStarted/Progress/Output/Finished`) and
the bounded `SessionObservation` stream (`session_observation.dart`).

**Fix shape.** (a) An **append-only** event file — `--events <path>` or
`<store>.events.jsonl` — one JSON line per observed activity/model event
(turn started, tool started/finished with the result's head, text
deltas coalesced per message, verdict, turn ended), capped per line (the
observation stream already retains 256 KB / 4096 events in memory, `:94-95`)
and never rewritten — the antigravity-1641 review's rule for any task log.
(b) `tina status <session>`: reads the store (`SessionStore.list()` +
`readDetails`, `store_io.dart:167-189,229-299`) and prints state, last
activity, pending turn, verdict, background jobs. **M, low risk** (a new
subscriber and a read-only command). Interacts with 2 and 4 (same
workstream) and with the parity review (append-only + byte cap).

### 4. Stop only observable by polling

**What the code does.** The goal run's end is the return code at
`cli.dart:435-438`; nothing is written. The remote engine already has an
exit-reason shape: `pipes.dart:159,182` emits `bye` with `reason:
'interrupt' | 'eof'`.

**Fix shape.** At the goal run's exit points write `<store>.status`
(atomically: temp + rename) with `{session, exit_code, stop_reason, detail,
turns, at}` and delete/rotate it on the next start; and/or `--on-exit
<cmd>` run with `TINA_EXIT_CODE`, `TINA_SESSION`, `TINA_REASON` in the
environment (git-hook style, never blocking the exit). **S, low risk**.
Interacts with 3 (the status command reads the same file) and 5 (the codes
it records).

### 5. Exit code 1 is ambiguous

**What the code does.** `goalsOperations['run']` (`operations.dart:39-50`)
collapses four different outcomes into `StopReason.error` + one message:
the turn ended non-complete (provider error mid-work, the breaker's hard
stop `loop.dart:1301`, 'tools-changed mid-turn' `1316`), `maxTurns`
exhausted, a verdict of `uncertain`, and the judge failing (quota, unparsable
— `goals.dart:380-420`). `session_requests.dart:212-217` maps `error` →
`failed`, `cli.dart:438` maps that to 1. The same 1 also covers any
non-goal request that fails. "Goal was not achieved" after a quota error is
exactly the judge-failure branch wearing the verdict's clothes.

**Fix shape.** Give the goal operation distinct results: `StopReason.
complete` (achieved), `cancelled`, and — for the error family — a detail
the CLI can key on, or better a typed reason in `SessionResult`; then map to
sysexits in `cli.dart:435-438`: e.g. `70 EX_SOFTWARE` not achieved (a
genuine verdict after the work), `75 EX_TEMPFAIL` judge/provider unavailable
(retry later), `69 EX_UNAVAILABLE` the turn died mid-work (provider/breaker),
`65 EX_DATAERR` goal input invalid, `130` cancelled. Print the verdict text
only when a verdict was actually reached. **S, low risk** (callers that
test for `!= 0` are unaffected; the harness gets the distinction it asked
for). Interacts with 1 and 4.

### 6. The 500-char goal limit fails silently

**What the code does.** `goalMaxTextLength = 500` (`goals.dart:31`);
`_validateGoal` (`goals/cli.dart:15-19`) throws `FormatException`. Passed as
an argument it is validated at **parse time** (`cli_schema.dart:70`), caught
at `cli.dart:79-82`: the reason is written to **stderr**, then the whole
`schema.help`, exit 64. Passed on stdin (`--goal -`), `prepare` re-validates
and `cli.dart:265-267` writes the reason to stderr, exit 64. So by code the
reason *is* printed — to stderr, after nothing on stdout, with the help
dumped after it. If the harness truly saw nothing, it kept stdout only or
lost stderr; worth one check against his capture before fixing what is not
broken.

**Fix shape.** Validation failures: one line, no help dump (`--help` hint
instead); write it to stderr and, in headless mode, also to stdout. Goal
from a file already exists in effect — `--goal -` reads stdin
(`goals/cli.dart:39-52`) — so document it and accept `--goal @path` as sugar.
**S, low risk.** No interaction with #118/#119 or the pty work.

### 7. Pipe warning noise — every bash result warns about pipeline exit codes

**What the code does.** Nothing in tina's code emits such a warning: no
"pipeline"/"exit status"/"pipefail" text exists in `tina_tools`, `tina_mode`,
`tina_shell` or the system instruction (`tina_system_instruction/lib/
component.dart:24-25` only says pipelines can stay plain bash). The bash
tool runs the string with `/bin/sh -c` (`bash_tool.dart:38-47`) — no
`pipefail`, so a pipeline's code is its last command's. The warning Nick saw
is most likely the **model's own caveat** (or a provider-side prompt), said
on every result because the shape is always the same.

**Fix shape.** Make the code correct so the caveat has nothing to warn
about: run the bash tool with `pipefail` — either `bash -o pipefail -c`
where bash exists (keeping `/bin/sh` as fallback), or keep `sh` and prepend
`set -o pipefail 2>/dev/null;` where the shell supports it (dash does not).
**S–M, medium risk**: the approval economy keys on the literal `-c` script
(`read_only_commands.dart:123,469`; `command_approval_store.dart:26`
matches `arguments.first == '-c'`), so a prologue changes the certified
readers' view and the saved-approval matching; switching the default shell
changes the environment every approved command runs in. Do it behind the
existing shell/shellFlag fields with the parsers updated, and add a test
that `yes | head -1; false` reports `false`'s code. No interaction with
#118/#119 or the pty work.

### 8. Image refusal misleads

**What the code does.** `read_tool.dart:76-81`: any file that `_looksBinary`
→ `ToolResult.error('File appears to be binary: $path')`. No image path
exists in the tools, although everything behind it does: descriptors carry
`supports_vision` (`tina_llm/lib/src/descriptor.dart:67,76`, resolved in
`provider_config.dart:237-238`, `models_dev.dart:60-61`), `ToolResult` has
`images: List<ImageBlock>` (`tina_core/lib/src/tools.dart:89,107`), and the
OpenAI-compatible and Gemini providers send `ImageBlock`s
(`openai_compatible_provider.dart:261,301`, `gemini_provider.dart:62`). So
the agent was right that *it* had no vision on that model — but the message
never says so, and nothing routes pictures to a model that can see them.

**Fix shape.** In `_read`: detect image MIME types by extension + magic
bytes (png/jpeg/gif/webp); if the configured model's descriptor has
`supports_vision`, return the bytes as `ToolResult(images: [ImageBlock])`
with a text note, capped (e.g. 5 MB, downscale is out of scope); else an
error that names the configured model and says it has no image input, and
that a vision model (naming the first configured one with `supports_vision`)
is needed. Routing pictures to another model mid-session is a bigger change
(a second provider leg) — defer. **M, medium-high risk**: image bytes enter
the context and the session log (`MessageAppendedEntry` with `ImageBlock`
data) and are re-sent on every later request until compaction — needs a
size cap and a check that compaction drops them; verify the wasm leg
(`tina_wasm`) can carry `ImageBlock` before enabling there. Interacts with
compaction and with #118 only in that #118's `asTypedList` remainder is the
PR 3 work that would make wasm-side image handling practical.

### 9. 680 zombies in the sandbox

**What the code does.** Every tool child is spawned through a trampoline
that calls `setsid()` (`apps/tina_cli/lib/src/process_launcher.dart:28-41`)
— a new session, detached from tina's terminal and process group (so a
Ctrl-C reaches the agent, not the command). On Linux the bwrap jail always
uses `--unshare-pid --die-with-parent` (`tina_tools/lib/src/sandbox_layout.
dart:260-261`): inside the jail bwrap is PID 1. tina reaps its own direct
children (`process_runner.dart:360-366` awaits `exitCode`; `killProcessTree`
on cancel/timeout), and `ProcessJobs.close()` stops every job at session
close (`process_jobs.dart:168-175`). What nothing reaps is an **orphaned
grandchild outside a pid namespace**: it reparents to the container's PID 1,
and a plain `sleep infinity` never calls `wait`. 332 Xvfb and 199 Dart build
hooks are exactly that shape — daemons spawned by tests and hook-run
compilers whose parent exited.

Two things make it worse together: item 10 — **bwrap was missing in the
image**, so the backend was pass-through and *no* command ran in a pid
namespace (bwrap as PID 1 reaps orphans in the jail in recent versions; it
could not help here); and the `dart` build hooks tina runs for its own
`dart test`/`dart build` run outside any jail.

**Fix shape.** (a) Image: run a real init as PID 1 (`tini`/`dumb-init`, or
`docker run --init`) — the complete fix for the harness, **S, no code**.
(b) Optional, tina: become a child subreaper (`prctl(PR_SET_CHILD_
SUBREAPER)` via dart:ffi on Linux, like the `setsid` call already in
`process_launcher.dart`) and reap `waitpid(-1)` in a side thread so
orphans of tina's own tree (hooks, jobs) die cleanly even under a non-
reaping PID 1 — **M, medium risk** (a new FFI path and a reaper thread; must
not steal `exitCode` from Dart's own `Process` waits). Verify the image's
bwrap version reaps as PID 1 before relying on it. Interacts with 10.

### 10. bwrap warning spam

**What the code does.** `sandboxPassThroughReasonFor` (`os_sandbox_runner.
dart:97-115`) yields "bwrap not found on PATH"; `describeEnvironment()`
(`814-824`) turns it into "OS sandbox unavailable (…): approved commands run
without OS confinement. The permission gate still applies." — and that text
is the **prompt section** the tools plugin adds on every prompt
(`tools_plugin.dart:264`, `601-631`), so the model reads it every turn and
echoes it in results. The once-per-runner warning that should have carried
it — `_warnOnce()` (`856-872`, with an `onWarn` callback) — is **dead code**:
it has no call site.

**Fix shape.** Install `bubblewrap` in the image (CI already does:
`.github/workflows/ci.yml`'s apt lists) — **S, no code**, and it restores
confinement, not just quiet. In code: call `_warnOnce()` once per runner at
the first run (so the TUI/status gets one prominent warning), and shrink
the prompt sentence to a short standing clause ("OS sandbox: unavailable;
commands run unconfined") instead of the paragraph. **S, low risk** (the
pass-through behaviour and `UnavailableBehaviour` are untouched). Interacts
with 9 (bwrap present also gives the jail its reaping init) and with the
notcurses pty work only in that the TUI's status strip is where a
once-per-session warning should surface.

### 11. Background job handles lost on resume

**What the code does.** `ProcessJobs` is memory-only: `_jobs` is a map in
the plugin (`process_jobs.dart:11-38`); a backgrounded command is reported
once as `CommandRunning(id, output)` (`135-136`) and the job's 64 KB tail
lives in RAM. Because every child is `setsid`'d (`process_launcher.dart:
28-41`), a SIGKILL of tina leaves the processes running; a clean stop
(SIGINT → `cli.dart:425-428` cancel → `assembly.shutdown()` →
`processJobs.close()`, `444-446`) kills them. On resume the new process has
an empty `_jobs`, the model's context says "job process-N is running", and
the `process` tool answers "No live job … Do not automatically rerun this
command" (`148`) — but with nothing to inspect, the model re-runs.

**Fix shape.** Persist a **job manifest** as a `PluginStateEntry` from
`ProcessJobs` (the plugin already has `loop.stateWriter` plumbing elsewhere:
`tools_plugin.dart:433-441`): on start `{id, pid, command, cwd, startedAt,
outputFile}`, on finish `{exitCode, at}`; and give each background job an
**append-only output file** (O_APPEND, byte cap — never the whole-buffer
rewrite the parity review flagged) so a resume can show what it printed.
On resume, `ProcessJobs.mountOn` rebuilds the list from the snapshot,
checks `kill(pid, 0)` (and the start time, against PID reuse), and the
`process` tool reports "started before the last stop; still running /
exited with N" instead of "no live job". Whether to re-attach the live
pipe is a design choice (not possible across processes — the file is the
truth). **M–L, medium risk**: the manifest is session-log state (resume and
rewind semantics apply — a cut must drop jobs launched after it, as
`tina_subagents` does at `subagents_plugin.dart:621-632`); the output file
must respect the sandbox's write grants and the parity review's rules.
Interacts with the parity review (F4, F8) and with 3 (the status command
lists jobs). Not with #118/#119 or the pty work.

### 12. A mid-turn nudge after a time or tool-call budget

**What the code does.** Nothing bounds a turn by default: the step limit is
off (`tina_step_limit/lib/tina_step_limit.dart:41-48`: 0 = unlimited; when
set, it `requestStop`s the turn at the next model call). The only mid-turn
remedies are cancellation and the breaker (identical failing calls,
`tool_breaker.dart`). The hook points for a nudge exist: `beforeModelCall`
can add a prompt section for the very next request, `requestStop` ends the
turn at that boundary, and `Host.deliverNotice` already steers a running
turn with a notice (`host.dart:521-534`).

**Fix shape.** A small plugin (or an option on step-limit): track wall time
and tool-call count per turn; at the first budget crossing add a prompt
section — "Time-box reached (N min, M tool calls). Stop starting new work;
commit what works, write the remaining plan to a file, and end your turn
with a summary" — and, if the turn is still going one budget later,
`requestStop` with that detail. Configurable, off by default, and the
budgets surfaced in the status (item 3). **M, medium risk**: a self-nudge
is a prompt the model did not earn and can be over-obeyed (abandoning work
that was about to finish); the stop must leave a resumable state, which is
why the nudge text asks for a written plan. Interacts with 1 (the empty-turn
continuation is the same mechanism with a different trigger) and 2.

## Recommended order

**Quick wins, ship first (all S, low risk, one PR): items 5, 6, 4, 10.**
They cut his supervision cost the most per hour of work: distinct exit
codes and honest verdict text (5) make every later run self-explaining; the
one-line validation reason (6) and the status file / `--on-exit` (4) let
the harness stop polling; installing bwrap in the image and wiring the
one-shot warning (10) ends the spam *and* restores confinement (and with
it the jail's reaping init, half of 9). Item 1 (the empty-turn continuation)
is also S and belongs in the same PR as 5 — same loop, same lines.

**One workstream: items 2 + 3 + 4 — "headless observability and steering"
(M).** The event file (3) is what the harness reads instead of SQLite; the
steering file/stdin (2) is what writes back; the status file (4) is the
compact form of 3. Build them together: one event schema, one status
reader. The append-only, byte-capped event file is also the right home for
item 11's per-job output later.

**Turn policy: items 1 + 12 (S + M).** The empty-turn continuation and the
time-box nudge are one mechanism (a bounded self-message at a model-call
boundary); 12 is the four- and ten-hour silent-stretch remedy he asked for.
Ship 1 first (cheap, measurable on his logs), then 12 behind a setting.

**Then:** 11 (job manifest + output files, M–L, after the event file
exists), 8 (images, M, needs the context-size check), 7 (pipefail, S–M,
needs the approval-parsing care), 9's subreaper (M, only if the image
cannot get a real init — it can, so likely never).

**Image-side, no code, today:** bwrap (10) and a real init (9).

## Workstream 2 + 3 + 4 — done (`asb/headless-observability`, tin-hobs)

One design, as the brief set it: **the session log is the only writer;
every other artifact — the `--pipes` event stream, the status file — is a
view of it.** Commits, each standing alone, on main `5211b90c`:

- `e52c7ab6` log: three facts the log dropped at its edge — the model per
  turn (`session_log.dart:297`, written `loop.dart:821`), why a turn that
  did not complete ended (`session_log.dart:529`, written `loop.dart:857`),
  a tool result's elapsed ms (`message.dart:113`, written `loop.dart:1322`).
- `1ef79228` item 3: `session_events.dart` — `SessionEventProjector`
  (`:84`) turns each entry into bounded events on its seq (turn_started,
  input, reply, tool_call with an argument digest, tool_result with name,
  outcome, elapsed, exit code, model_response, turn_ended, error,
  recovery, goal, mode, compaction/cut, state); `pipes.dart` `events` op
  (`:621`, `:711`) pages it and streams it live filtered by `kinds`, with
  `nextAfterSeq` as the resume cursor; live `event`s beside `entry`s
  (`:301`), only after the op. Tests `session_events_test.dart` (5),
  `pipes_events_test.dart` (1, real process).
- `276ba1a0` loop: `input_rewritten` names only the plugin that rewrote
  (found on the way — every later plugin was logged as an author).
- `d0313f95` item 2: `steering_plugin.dart` — `<store>.steer`, read once
  at each boundary and consumed: `onInput` (`:139`, a turn's start: a
  rewrite), `beforeToolCall`/`beforeModelCall` (`:158-161`, `_atBoundary`
  `:163`): `steer:` → `loop.offerInput` (`:179`), `stop:` →
  `requestStop('steering', detail)` (`:144`, `:168`). The loop's seams it
  rides: the yield at `loop.dart:940/967/1106/1157`, remaining calls
  refused at `:1178/:1240`, a cancelled phase broken at `:690` (a stop at
  a guard prevents the approval ask), the queue drained at `:770` (the
  steered turn runs inside the same send, so a goal loop carries on).
  Registered `plugin_catalog.dart`, default in `assembly_config.dart`;
  README "Headless runs". Tests `steering_plugin_test.dart` (12).
- `881df34c` item 4: `run_status_view.dart` — `liveRunStatus` (`:118`)
  derives phase / model / spend / last tool / last error / steer pending
  from the log plus the live question; `RunStatusFile` (`:246`) is
  change-gated, atomic, and serializes every write through one queue so
  the exit record (`finish`, `:295`) is the file's last content; wired in
  `cli.dart` (`:456-490`: on every notification, a directory watch for the
  steer file, closed before the exit record). The file's contract, stated
  in `run_status.dart`: it exists from the run's start; a record without
  `exit_code` is the live view, the record with it is the end. Tests
  `run_status_view_test.dart` (10), `headless_status_test.dart` (1, real
  process).

Anchors re-verified on the branch: persistence 91/91 (lease, prefix
recovery, resume), providers 95/95 (empty-completion, web-search), llm
78/78, goals 27/27 (goal before first send), step_limit 12/12, host
108/108, mode 68/68, engine 120/120; the full `tina_cli` suite and what
CI must confirm live are in tin-hobs.

## Items 1 + 12 — done (`asb/turn-policy`, tin-tp0l)

One mechanism as the order above framed it — a bounded self-message at a
model-call boundary — with two triggers, on main `29d9c96d` (#131):

- `723f65f1` **item 12**: `packages/plugins/tina_turn_policy` —
  `TurnPolicyPlugin` (order -400, default on, Settings → Limits). The
  budget is model CALLS in the turn (`model_calls_per_turn`, 60; 0 off),
  not wall time — the same on every machine and model, and a healthy turn
  in one long build is never a runaway. The notice is the engine's own
  boundary seam, `c.requestTail` (the context budget's), carried in one
  request after the tool results and counted like any user input — never
  `offerInput`, which would end the turn and reset the budget. Once per
  turn; `second_nudge` adds a final one at twice the budget; at three
  times the budget the turn ends as a FAILURE through a new engine seam,
  `requestStop(failure: true)` → `StopReason.error` with the diagnostic
  (calls, time, what the notices said, what to do), attributed
  `tina/turn-policy` / `turn_policy` and marked `failure: true` on the
  `turn_ended` entry — the status file's `last_error`, the `error`
  event, `goal/turn-failed`. `aggressive` (off): failure at the budget.
  Steering preempts: a stop or a queued steer at the same boundary means
  the request under construction is never sent — no call counted, no
  notice spent; the steered turn starts at zero. Tests
  `turn_policy_test` (12), `apps/tina_cli/test/turn_policy_test.dart` (4,
  the real assembly), engine `policy_hooks_test` (+1).
- `723f65f1` **item 1**: `runToGoal` — a complete turn with no reply and
  no tool result is a stall; the first of two consecutive stalls sends
  `emptyTurnContinuation` ("You produced no output and ran no tool… Act
  now, or state exactly what blocks you.") as the next input, the judge's
  verdict for the empty turn left unread; the second is judged and the
  verdict decides. #127 already fails a truly empty provider completion
  loudly; this is the loop's backstop. Tests `operations_test` (+2).
- `8512a5fd` (the `tin-ctxf` follow-up, same branch): the wasm engine
  mounts `tina/auto-compact`; what it exposed — compaction must run
  before the context projection and leave a projection-served view alone;
  a projection-owned view takes one splice per session, then the plugin
  stands down — is in tin-tp0l.

Still open from this list: 7, 8, 9 (image-side), 11. Not inherited by
subagents (their own plugin set); not mounted in wasm (the plugin is
pure Dart — a registry definition away).

## The tail — 7, 8, 9, 11 done (`asb/tail-fixes`, tin-tail)

Each fact re-verified on main `334c7f99` first; two of the four were not
what the triage assumed, and the fixes follow the findings:

- `42a64939` **item 7**: tina emitted no pipeline text (the caveat was
  the model's; `/bin/sh -c` had no pipefail). The bash tool now runs
  `bash -o pipefail -c` where bash exists (`tina/tools/pipeline_exit_codes`,
  on; `/bin/sh` fallback) so a pipeline reports its failing stage; a
  producer cut by its consumer (SIGPIPE 141, every later stage 0) is
  `exit code: 0` with a note, never an error block; `shell_request.dart`
  makes both request forms one script for the approval store, the
  certified readers and the question.
- `2b4cf8b4` **item 8**: `binary_kind.dart` reads magic bytes (PNG/JPEG/
  GIF/WebP/BMP/ICO + PDF/ZIP/gzip/zstd/tar/ELF/PE/wasm/SQLite); `read`
  refuses images by name with size and dimensions — "tina cannot view
  images … retrying, renaming or converting the file will not change
  that" — other binaries with a hint, and returns SVG as the text it is.
  No vision leg (8b stays a follow-up).
- `6467d847` **item 9**: the leak was orphans re-parented to a
  non-reaping PID 1, not tina's own children (the VM reaps those). The
  fix is `prctl(PR_SET_CHILD_SUBREAPER)` at startup — the VM's SIGCHLD
  handling then reaps the orphans. A `waitpid` reaper thread was probed
  and REJECTED: it aborts the VM when it wins a child. 9a (a real init in
  the image) stands.
- `32c085d3` **item 11**: detached jobs are recorded in the session log
  (`tina/tools` state, latest wins; the log stays the only writer) with
  id, command, pid, start time, workspace and log position; on resume the
  `process` tool reports "started before the last stop; no longer
  attached (pid may not exist)" with a live pid check (alive, gone, or a
  reused pid) and the exit code when it finished; no re-attachment; a cut
  drops the records after it and stops their jobs.
- `b4253f6e` chore 1: `engine_registry_admin_test` never ran (tagged
  `wasm-runtime`, excluded by CI, included nowhere); its pins moved to a
  source-level test that runs, the exclusion flag is gone, and the gap it
  hid is recorded — no CI job boots the wasm engine.
- `f785c287` chore 2: `tool/mistral_json_mode_check.py`, key from the
  environment only. No key here: **unverified**.

Still open from this list: 8b (the vision leg) and the image-side halves
of 9 and 10 (a real init, bwrap in the image).

## What worked well and must not break

- **Resume**: 14 terminations, the store never corrupted. That is the
  insert-only log (`store_io.dart`), `checkGaps`, and the loop's
  "unfinished turn replays from its input" rule (`session_log.dart`'s snap
  rule). Everything above that adds state to the log (11's manifest, 2's
  steering inputs) must go through the same append-only path and respect
  cuts — never a side file that resume trusts more than the log. The
  session store's new `synchronous=NORMAL` (`.tickets/session-store-
  synchronous-normal.md`) keeps exactly this property: its recovery harness
  kills the writer around COMMIT and reads every acknowledged entry back.
- **Goal on first turn**: `GoalChangedEntry` is written before the first
  `send` (`goals.dart:346-353`), so the goal is in the log before any model
  call; item 1's continuation must keep the goal text and the first-turn
  shape untouched.
- **Sequential tool log**: results are appended in call order, each after
  its tool, before the next request (`loop.dart:1285-1294`); the event
  file (3) must be a *view* of that order, never a second writer.
- **Uncapped turn length**: the step limit is off by default; 12's nudge
  must not become a cap by accident (the stop after grace is the only hard
  edge, and it is opt-in). *Amended by tin-tp0l (brief-approved): the turn
  policy's ceiling — three times its budget, 180 calls by default — IS a
  cap, deliberately and on by default ("never an infinite loop"); it is
  loud, attributed and resumable, and `model_calls_per_turn = 0` removes
  it. The step limit stays the per-round opt-in. The decision is recorded
  in tin-tp0l with the one-line change that would make the ceiling
  follow `second_nudge` instead.*
- **`--yolo` never blocking**: `cli.dart:89,450-455` → `AssemblyOptions.
  yolo`; headless uses the stream approval channel (`cli.dart:383`), so
  every approval in a headless run is auto-granted under yolo and would
  otherwise wait for a human who is not there. Items 7, 8 and 10 touch the
  approval and sandbox text; none may introduce a new ask in headless mode.
