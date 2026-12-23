---
id: antigravity-1641-parity-review
status: closed
deps: []
links: [session-store-synchronous-normal]
created: 2026-12-15T00:00:00Z
type: chore
priority: 2
assignee: Nick Fisher
tags: [review, io, write-amplification, process-tools, session-store, tui, wasm]
---

# Parity review: does tina have the antigravity-cli #1641 failure class?

Reference: google-antigravity/antigravity-cli#1641 (read in full, 21
comments). The bug: a background task's output file is **truncated and
rewritten in full on every ~1 s flush** while the command runs (287 GB
written in ~3.5 h for a 25 MB log; controlled repros since show one
full-file rewrite per progress tick, 70 000×–5 000 000× amplification,
confirmed to reach the flash on ext4/btrfs/NTFS/APFS), and the task was
**orphaned** — its turn had ended, nothing read or cancelled it. Secondary
amplifiers in the same product: a 150 ms-debounced SQLite upsert of the
whole step payload under `synchronous=FULL` (#1486), and whole-file
rewrites of transcript JSONL per tick.

Scope: `asb/dart2wasm-ffi-p2` at `6bfe8bfa` (main `cb72ff9f` plus that
branch; `/tmp/tina-pr117` shared every relevant path), the native CLI
(`apps/tina_cli`), the engine (`tina_engine_2`, `tina_core`), the
plugins, the wasm engine (`tina_wasm`), the Rust host (`host/`), and
the CI/smoke tooling. Review only; no code changed. Evidence is
**measured** where this container allowed it (two micro-measurements,
marked) and **reasoned** from code elsewhere, marked per finding.

**Landing note.** This copy is committed on `asb/session-normal` (main
`7da301aa` plus the `synchronous=NORMAL` change,
`.tickets/session-store-synchronous-normal.md`). Every `file:line` below
still cites `6bfe8bfa`. Of the 52 files cited with line numbers, 48 are
byte-identical on this branch; the other four only move, and the
original numbers are left in place:

- main moved since the review's base: `plugin_catalog.dart:685-712` is
  now `666-693`; `tina_wasm/bin/tui.dart` gained two lines above both
  citations (`273-278` → `275-280`, `358-366` → `360-368`);
- this branch's NORMAL change: `store_io.dart` is +24 above `append`
  and +28 from `append` on — `append` itself is `240-253` and its doc
  no longer says "FULL transaction"; `database.dart:25-37`
  (`_setPragmas`) is now `57-70` and takes a `TinaSynchronous` level
  (the contract doc is `database.dart:27-54`).

Two statements are superseded by that change and left as written: §1.3
measures the store under FULL — the session store now opens at NORMAL,
so its NORMAL column is what the store pays today and the FULL column is
the pre-change baseline — and the §5 guard "consider
`synchronous=NORMAL`" is implemented on this branch; every other store
keeps FULL.

## Headline

**tina does not have the bug today.** Nothing in tina captures a running
process's output to a file: output is captured in memory (bounded tails)
and persisted **once**, as the tool's result, when the command completes
or is backgrounded. There is no periodic flush loop over a growing
buffer anywhere on a hot path, and nothing rewrites a file on a timer.
The two places that do write a whole file on a repeating event are (a)
opt-in and per model call, not per second, and (b) the wasm engine's
session store, which uses the antigravity *mechanism* (`O_TRUNC` + whole
log) at the opposite frequency — once, at shutdown — and has the inverse
risk (a crash loses the session).

Three things worth guarding before they become the bug:

1. the foreground capture's **in-memory** tail is rewritten whole per
   chunk (`+=` then `substring`), O(limit) per chunk — measured at
   ~3.2 ms of CPU per 4 KB chunk for the 1 MB tail, so a chatty
   foreground command saturates a core and throttles to ~1.2 MB/s. It is
   the same algorithmic shape as #1641 applied to RAM instead of a file,
   and it is exactly the buffer someone would persist if task logs were
   ever added;
2. every per-chunk `ToolOutput` republishes a session **snapshot** that
   carries each active tool's 64 KB output head — to the pipes/remote
   TUI that is O(chunks × 64 KB) of JSON and pipe writes (not disk);
3. the wasm session store writes nothing until the component's export
   returns; a multi-hour TUI session that traps loses everything, and
   the obvious "fix" (flush periodically) would introduce #1641 verbatim
   unless it is done as an append.

## Method

- Enumerated every non-test file write in the tree (`writeAsString*`,
  `openWrite`, `FileMode.write*`, `RandomAccessFile`, SQLite
  `INSERT/UPDATE`), every `Process.start` and every periodic `Timer`, and
  followed each to its trigger (the sections below cite `file:line`).
- Measured the native session store's per-transaction disk cost with
  Python's `sqlite3` under tina's exact pragma set (§1.3).
- Measured the process tools' tail-buffer cost with a Dart replay of the
  two `add()` bodies (§3.2).

## 1. Full-file rewrite on periodic flush

### 1.1 Where running-process output goes (clean)

| Path | Capture | Persisted | Verdict |
| --- | --- | --- | --- |
| `tina_tools` `IoProcessRunner` — `process_runner.dart:308-333`, `386-400` | in memory: `_CapturedOutput`, a 1 MB tail per stream; each decoded chunk also handed to `control.onOutput` | never by the runner | clean: no file, no timer; see §3.2 for the CPU cost of the tail |
| `tina_tools` `ProcessJobs` (background jobs) — `process_jobs.dart:19-27`, `73-76`, `135-136` | in memory: a 64 KB tail; after detachment (`CommandRunning`) the output is **not** forwarded to the host at all (`if (!job.detached)`) | never | clean: a background job is disk-silent and IPC-silent for its whole life |
| Tool result → session log — `process_tool_base.dart:112-144`, `loop.dart:446-464` | the completed command's stdout/stderr tails become ONE `MessageAppendedEntry` | one SQLite transaction at completion | clean: write ∝ output size, once |
| `bash`/`exec`/`process` under `tina/shell` — `tina_shell.dart:19` | same `ProcessJobs` | same | clean |
| Engine launcher — `engine_launcher.dart:77-95` | 8 KB in-memory stderr tail | never | clean |
| Rust host stdout — `runner.rs:1939-2007` (`TrackedStdout`) | pass-through to the host's stdout + two counters | never | clean |
| Case runner / fixture scripts — `wasm_test.sh`, `sibling_order_test.sh`, `link_failure_cases.sh` | shell redirection `> case-output.jsonl` | the OS appends the stream once | clean |
| CI smokes — `tool/ci/run_release_smokes.py:28-38`; `tool/smoke_*.py` pty drivers | pty reads into memory; one log per suite as the subprocess's stdout | OS append | clean |
| `tina_console` traces — `input_log.dart:60-63,170-201`, `paste_audit.dart` | env-gated (`TINA_INPUT_TRACE`, `TINA_PASTE_AUDIT_LOG`), rate-limited (20 lines/s), `FileMode.append` + flush per line | append-only | clean (opt-in debug aids) |

No pty path exists for tool children: `startCapturedProcess`
(`captured_process.dart:15-33`) uses pipes and the exec trampoline drops
the controlling terminal, so a TUI app run as a tool never gets a tty to
redraw to (it may still *write* escape sequences, which are then just
bytes in the tail). The only `openpty` in the tree is the console's own
init-reply detour (`init_reply_guard.dart:562-605`), not a capture path.

### 1.2 Findings

**F1 — the wasm session store rewrites the whole log, once, at shutdown
(the #1641 mechanism at the opposite frequency).**
`packages/libraries/tina_wasm/lib/src/wasi_session_store.dart:6-12,218-237,302-314`:
every `append`/`updateDetails` only pushes a line onto an in-memory
`_lines` list; `flush()` serialises the entire log and writes it through
WASI with `truncate: true` at offset 0. The only callers are the
composition roots' `finally` blocks (`bin/engine.dart:241-247`,
`bin/tui.dart:273-278`), after `assembly.shutdown()` and before the
component export returns. So: **zero** durable writes during a session,
then one whole-file write of the session's full size at exit.
- Worst case for disk: one write of the final log size (a long session:
  tens of MB) — negligible.
- The inverse risk (reasoned): a trap, an epoch kill, a `kill -9` of the
  host, or a power loss loses the **entire** session — the native store
  would have lost at most the tail. The store's own `checkGaps` doc
  (`store_io.dart:345-351`) describes "WAL truncation on a crash can
  legitimately lose only the tail"; the wasm store has no such tail to
  lose because it has no WAL — it has nothing on disk until exit.
- Antigravity pattern present? Mechanism yes (O_TRUNC + whole buffer),
  trigger no (no periodic flush, no orphan rewrite). If anyone adds a
  periodic or per-turn `flush()` here as a durability fix, it becomes
  #1641 verbatim (log size × flush rate). The guard is in §5.

**F2 — the context mirror rewrites the whole working context per model
call (opt-in).** `tina_dynamic_context/lib/src/context_plugin.dart:269-284`
calls `mirror.synchronize` in `beforeModelCall`, which always ends in
`_publish` (`context_file_mirror.dart:107-124`): the entire message list
as indented JSON, `writeAsStringSync(..., flush: true)` (an fsync) into a
temp file, renamed over `live.json` in a session temp dir.
- Not default: `tina/dynamic-context` is absent from `defaultPluginIds`
  (`assembly_config.dart:44-66`) and marked experimental
  (`plugin_catalog.dart:685-712`).
- Worst case (reasoned): at the default 32 000-token budget
  (`context_settings.dart:3`) the document is ~0.2 MB; an agent in a fast
  tool loop makes one model call per second → ~0.2 MB/s of fsync'd
  writes, ~0.7 GB/h, ~17 GB/day — the lower end of the reported
  antigravity numbers, and quadratic in nothing (bounded by the budget).
- Antigravity pattern present? Whole-file rewrite per repeating event,
  yes; the event is a model call (seconds apart), not an output flush;
  opt-in. A guard (cap or append-only snapshot + tail) belongs in the
  plugin if it ever goes default.

**F3 — `GraphStore.save` rewrites the whole index graph non-atomically
(dormant).** `tina_index/lib/store.dart:20-28` writes `graph.json` with a
plain `writeAsStringSync` (no temp file; `load` treats a torn write as
"rebuild", so it is self-healing). No caller exists in `apps/` or
`packages/` outside tests (`tina/index` is in neither the catalog nor the
defaults). Dormant; note for when it is wired: a watcher-driven save
would be a per-file-change whole-graph rewrite.

### 1.3 Measured: what one append costs under tina's pragma set

The native session store is append-only by construction
(`tina_sqlite/lib/src/entry_log.dart:1-5,48-71`: "one table, inserts
only… no update and no delete"); `SessionStore.append` is one FULL
transaction per call (`tina_persistence/lib/src/store_io.dart:216-225`),
and every connection sets WAL + `synchronous=FULL`
(`tina_sqlite/lib/src/database.dart:25-37`). Measured with Python's
`sqlite3` (same pragmas, default 4 KB pages, `/proc/self/io write_bytes`
per autocommit INSERT, this container):

| Row payload | `write_bytes` per commit | Amplification | Latency, FULL | Latency, NORMAL |
| --- | ---: | ---: | ---: | ---: |
| 2 KB (a turn/usage entry) | 12 370 B | 6.2× | 8.7 ms | 0.08 ms |
| 64 KB (a background job's tail as a tool result) | 78 848 B | 1.2× | 9.3 ms | 0.13 ms |
| 1 MB (a foreground command's stdout tail) | 2 024 243 B | 2.0× | 21 ms | 12 ms |

Reading: the cost is **per event**, linear in the payload, with one
fsync (~9 ms) per appended batch — the #1486 class (commit frequency ×
FULL sync), not the #1641 class (file size × tick rate). The 2× on the
1 MB row is WAL checkpointing (every page is written twice: WAL, then
main db). The loop dispatches every `_append` synchronously
(`loop.dart:446-464`), so the persistence plugin commits once per entry
or batch (`persistence_plugin.dart:104-107,116-139`): per message, per
tool result, per turn event, per plugin-state change. A redraw-heavy
child adds **one** such commit, at its completion. A misbehaving model
polling `process status` once a second adds a 64 KB commit per poll
(`process_jobs.dart:160-162` returns the tail as the tool result) —
model-driven, bounded by the turn, and visible as context growth.

## 2. Orphaned background tasks

### 2.1 Findings

**F4 — process jobs outlive their turn by design, bounded by their
timeout, reaped at session close (clean of the disk pattern; a memory
retention note).**
- A `background: true` job keeps running after the turn ends:
  `ToolsPlugin.onTurnEnd` (`tools_plugin.dart:538-544`) does not touch
  jobs; "Jobs belong to this session and do not survive exit" is the
  documented contract (`process_jobs.dart:186-187`).
- Lifetime is bounded even when nobody ever inspects it: the runner's
  timeout timer (`process_runner.dart:340`, default 10 min,
  model-settable with **no upper cap** — `bash_tool.dart:130-134`)
  kills the process tree ("The timeout still applies",
  `bash_tool.dart:114`). Nothing runs "forever" unless the model asks
  for a huge timeout.
- Reaping: `closeSession` → `processJobs.close()` stops and awaits every
  job (`tools_plugin.dart:546-553`, `process_jobs.dart:168-175`); the
  native headless, native TUI, remote-TUI and `--pipes` paths all reach
  `assembly.shutdown()` in a `finally` (`cli.dart:345-347,395-397,444-446,463-466`;
  wasm: `engine.dart:241-247`), and the remote engine sees stdin EOF when
  the TUI dies (`pipes.dart:176-186` → `_finish`). A permission-mode
  switch also cancels every running job (`tools_plugin.dart:159-161`).
- Cost while orphaned: zero disk, zero IPC (detached output is not
  forwarded, §1.1), 64 KB of memory for the tail. Finished background
  jobs stay in `_jobs` until the session closes (`process_jobs.dart:94`
  removes only jobs that finished before backgrounding) — ~64 KB each, so
  a session that starts a thousand background jobs retains ~64 MB.
  Memory, not disk; a note for the F4 guard.
- Antigravity pattern present? The orphan exists (unwatched after the
  turn), but it is inert: nothing is written for it, and it dies at its
  timeout.

**F5 — sub-agents outlive the parent's turn by design and are observed
(clean).** `tina_subagents/lib/src/subagents_plugin.dart:536-543`: a
settled child hands its answer to `parent.deliverNotice`, which starts a
parent turn when idle — so completion is always observed. Children are
stopped on session close (`563-571`) and on a rewind (`622-633`: a
`CutEntry` or `ContextClearedEntry` stops every job launched after the
cut), bounded by `maxDepth`, `maxConcurrency` and a token budget
(`332-342`).

**F6 — wasm `tina:process` children cannot outlive the store (clean).**
`host/src/tina_process.rs:78-82,215-228`: `kill_on_drop(true)` — "an
engine that never waits or kills still cannot leak a child". Output
streams back through component-model streams; no file.

**F7 — no unbounded poll/retry loops found (clean).** Every periodic
`Timer` in non-test code is a UI ticker that stops on detach or when
idle (`chat_tui.dart:165-176`, `token_rate_gauge_view.dart:56-59`,
`bg_view.dart:151`, `channel_pane_view.dart:176,186-190`,
`tui.dart:358-366` size poll; all in memory). The release checker is
TTL- and backoff-gated (`release_checker.dart:318-352,398-417`). The
classification timeouts are one-shot. `ProcessJobs._wait`'s timer is
cancelled in `finally` (`process_jobs.dart:111-116,137-139`).

## 3. Redraw-heavy output handling

### 3.1 What a `\r`-storm costs today

A child emitting constant carriage-return progress or full-screen
redraws is just a byte stream to tina: pipes, `systemEncoding.decoder`,
the tail. Nothing is line-buffered to storage; nothing touches SQLite
per chunk (the entry log has no update path at all, §1.3). Disk cost: one
commit at completion (§1.3). So the antigravity "573 GB for a 38.9 MB
task log" shape is absent.

### 3.2 Findings

**F8 — the foreground capture rewrites its whole tail per chunk, in
memory (measured).** `_CapturedOutput.add`
(`process_runner.dart:386-400`): `_text += text; if (_text.length >
limit) _text = _text.substring(_text.length - limit)` — once the 1 MB
tail is full, every chunk copies 1 MB (2 MB in memory: Dart strings are
UTF-16). `_Job.capture` (`process_jobs.dart:24-27`) has the same shape
with a 64 KB tail. Replaying the two bodies over 4 KB chunks (JIT,
this container):

| Total output | Tail | Wall time | Per 4 KB chunk |
| --- | ---: | ---: | ---: |
| 64 MB | 1 MB (foreground) | 52.6 s | **3.2 ms** |
| 64 MB | 64 KB (background) | 1.2 s | 0.07 ms |

Consequence (reasoned from the measurement): a foreground command that
emits ~1 MB/s in 4 KB chunks costs ~0.8 s of CPU per second in the
agent's own event loop; at ~2 MB/s the loop is saturated, the pipe
backpressures, and the command is throttled to ~1.2 MB/s while a core
burns. A `-O4` build loop or a test runner with per-test progress lines
gets there easily. Not disk wear; the same O(buffer × chunks) shape as
#1641 applied to RAM, on the exact buffer a "task log" feature would
persist. A chunk list concatenated once at the end (or a ring buffer)
makes it O(chunk).

**F9 — each foreground output chunk republishes a snapshot carrying the
64 KB output head over the pipes (IPC, not disk).**
`loop.dart:1237-1244` → `ToolOutput` per chunk → `host.dart:121-159`
appends to `state['output']` (a 64 KB head, rebuilt by string
concatenation per chunk) → `_changed()` (`host.dart:247-257`, coalesced
per microtask) → `_publishSnapshots` (`228-233`) → the pipes session
queues `_snapshotEvent(snapshot)` per update (`pipes.dart:287`), whose
`activeTools` is the whole map (`444-467`). Worst case: C chunks/s ×
~64 KB of JSON + pipe writes per active tool — ~6 MB/s at 100 chunks/s,
self-limiting through the bounded outbound queue (`pipes.dart:117-118`,
1024 events / 8 MB, oldest dropped with an `overflow` marker) and
through backpressure. The in-process TUI pays the same snapshot rebuild
without the pipe. Detached jobs are exempt (§1.1). This is the
"IPC pipe traffic" amplifier the issue's cleanroom analysis sets aside
as minor; same verdict here.

**F10 — tina's own TUI emits ~25 small frames per second while a turn is
in flight — the trigger shape a #1641-style parent would amplify.**
`conversation_panel.dart:89,278-290`: while busy, the "comet" rail
animation registers a 40 ms animation (`screen.dart:479-493`, 25 Hz) and
repaints the rail delta each tick; the chat preview and token gauge tick
at 160 ms while busy (`chat_tui.dart:165-176`,
`token_rate_gauge_view.dart:56-59`). Idle, nothing repaints (every ticker
early-returns on `!_busy`), and the backends emit only changed cells
(notcurses diffs; the ANSI backend is driven by the Screen's dirty-row
frame, `screen.dart:324-360`). So terminal bytes ∝ change, not time —
but a long foreground tool call keeps the turn busy and the comet
sweeping: ~25 writes/s of a few dozen bytes for up to the command's
timeout. Run under a pty captured by a parent with the #1641 bug, that
is the "status line updating each second" that started the report, at
25× the frequency. Not tina's bug to fix; recorded so the trigger is
known. A non-TTY stdout disables all of it (`passthrough`).

**F11 — could the notcurses pty work introduce the bug?** Not by
itself. notcurses renders to the terminal and diffs cells; it captures
nothing. The ways it could: (a) if the TUI leg ever gains a transcript or
screen log written per frame — today the only TUI-side file writes are
the two env-gated, rate-limited append traces (§1.1); (b) if the host
(`host/src/tui.rs`, the wasm TUI leg) adds frame capture — today the host
writes guest bytes straight to its stdout (`TrackedStdout`, §1.1) and the
session store once at exit (F1). The guard is to keep any such log
append-only with a byte cap, never whole-buffer.

## 4. Write amplification generally

Every non-test write site, its trigger and its shape (reasoned from
code):

| Site | Trigger | Shape | Unchanged-rewrite guard |
| --- | --- | --- | --- |
| Session store append — `store_io.dart:217-225` | each appended batch (message, tool result, turn event, plugin state) | INSERT, one FULL transaction | n/a (append-only) |
| `SessionStore.updateDetails` — `store_io.dart:196-208` | details/model change | INSERT of a fresh marker row | caller dedupes on the encoded JSON (`persistence_plugin.dart:141-150`) |
| Plugin-state snapshots — `tina_tasks/goals/plans/mode/subagents`, `persistence` settings (`stateWriter` users) | each change to the plugin's state | one entry (whole snapshot of that state) appended to the session log | settings snapshots dedupe on the encoded value (`persistence_plugin.dart:85-98`); the prefix snapshot is written from its change listener (`tools_plugin.dart:433-441`) |
| Channel delivery checkpoint — `sqlite_channel_store.dart:277-298`, `channel_watcher.dart:55-68,123-146` | per turn with new channel messages (scan) and per acknowledged batch | in-place `UPDATE` of one small JSON row, CAS on `revision` | writes only when the revision moves; ≤ 2 commits per turn |
| Classification catalog — `category_store.dart:56-70,79-93`, `adaptive_classifier.dart:67` | each learned input classification (per prompt in auto mode) | whole catalog (≤ 4 MB cap, typically KB), temp + fsync + rename, under a lock | per user prompt, not per tick |
| Command approvals / path grants — `command_approval_store.dart:628-658`, `path_grants.dart:137-162` | a user's "always" decision or removal | whole small file, temp + rename + chmod under a lock | per decision |
| Config TOML — `config_document.dart:302-322` | a settings/plugin change | whole file, pending + rename | per user change |
| Wasm settings TOML — `preloaded_settings_backend.dart:76-93` | a settings write | whole file | per user change |
| History catalog — `history_catalog.dart:36-51` | a visited store | one small file per store, temp + rename | **skips the write when the content is unchanged** |
| Release cache / defer — `release_checker.dart:318-352,396-422` | a check | two small files | TTL + backoff |
| Plugin cache — `plugin_cache.dart:46-74` | an install | component + `install.json`, flush | per install |
| Sandbox home lease — `sandbox_home.dart:140-146` | session start | one lock file | per session |
| Default workflow — `workflows.dart:153-159` | first run | existence-guarded | yes |
| `write`/`edit` tools — `io_file_system.dart:38`, `atomic_write.dart` | each model file write | whole file / temp + rename | per tool call |
| Wasm session store — F1 | shutdown | whole log, truncate | n/a (once) |
| Context mirror — F2 | per model call (opt-in) | whole context, temp + fsync + rename | **none** (rewrites an unchanged context every call) |

No "config/session state written on every tick" exists: settings,
details and checkpoints are all change-gated. Two read-side costs are
worth knowing though they are not writes: `SessionStore.list()`,
`readDetails()` and `_registryKey()` each scan and JSON-decode **every
row of every session** in the one shared table (`store_io.dart:167-189,
229-299, 302-309`), and a resume calls `list()` (`persistence_plugin.dart:66`) —
O(total store size) per resume and per history listing; and the
classification store re-reads its catalog under a lock on every learn.

**F12 — observability gap (not a write-amplification issue).**
`input_log.dart:55-60` says the always-on dropped-key warning goes
"through `package:logging`, i.e. the app's `~/.tina/tina.log`". No
`Logger.root.onRecord` listener exists anywhere in `apps/` or `packages/`
outside tests, so that warning — the documented freeze signature — is
written nowhere by default. Not fixed here (not a one-liner: it needs a
decision on where the app log goes), recorded so the comment is not
trusted.

## 5. Verdict and guards

| Failure class | tina today | Notcurses pty work | Guard |
| --- | --- | --- | --- |
| 1. Full-file rewrite on periodic flush | **No** on any hot path. The mechanism exists twice: the wasm session store (once per shutdown, F1) and the opt-in context mirror (once per model call, F2). | Cannot introduce it by itself (F11) | If the wasm store gains a periodic flush, make it an **append** of the new lines (WASI `open` without `truncate`, write at `offset: length`), and add a test that bytes written during a streaming tool call are independent of the chunk count (`/proc/<pid>/io` on Linux). Same rule for any future task/screen log: append-only, byte cap. |
| 2. Orphaned background tasks | Jobs outlive their turn **by design**, bounded by their timeout (no upper cap), reaped at session close and on mode switch; disk- and IPC-silent (F4). Sub-agents' completion is always observed (F5); host children are `kill_on_drop` (F6). | No change | Surface, don't kill: flag detached jobs whose turn has ended in the next prompt section / status (count + age), cap `timeout` at a sane maximum, and drop finished jobs from `_jobs` after their result is read (the 64 KB-per-job retention). |
| 3. Redraw-heavy output | Disk-neutral (one commit at completion). Two amplifiers off-disk: the O(limit)-per-chunk tail (F8, measured 3.2 ms/chunk at 1 MB) and the 64 KB-head snapshot per chunk (F9); the TUI's busy animation is a 25 Hz trigger for a buggy parent (F10). | Same | Replace the tail `String +=`/`substring` with a chunk list (or ring) assembled once on read; send `activeTools.output` as a delta or cap the per-snapshot head (e.g. 4 KB) in the pipes protocol. |
| 4. General write amplification | Append-only store with per-event commits (one fsync each, §1.3); every state write is change-gated and atomic except the dormant `GraphStore.save` (F3). | No change | Consider `synchronous=NORMAL` for the session store (WAL + NORMAL loses at most the last transactions on power loss, not on crash; 100× cheaper per small commit here) — a decision for the owner, not a review fix. Wire `GraphStore.save` atomically before it gets a watcher. |

Clean paths, in one line each: process output capture (in memory,
persisted once); background jobs (silent after detachment); Rust host
stdout and `tina:process` (pass-through, `kill_on_drop`); the engine
launcher's stderr tail (memory); the entry log (insert-only); details,
settings, checkpoints, the history catalog (all skip unchanged writes);
the release checker (TTL + backoff); the console traces (env-gated,
append-only, rate-limited); CI smokes (OS-appended logs).

## Files read for this review

`packages/plugins/tina_tools/lib/src/{process_runner,process_jobs,
process_tool_base,bash_tool,exec_tool,captured_process,tools_plugin,
command_approval_store,path_grants,sandbox_home}.dart`,
`packages/tina_engine_2/lib/src/{loop,session_observation,tee_provider}.dart`,
`packages/tina_core/lib/src/session_log.dart`,
`packages/tina_host/lib/src/host.dart`, `apps/tina_cli/lib/src/{pipes,
engine_launcher,cli,assembly_config,plugin_catalog,plugin_settings}.dart`,
`packages/plugins/tina_persistence/lib/src/{persistence_plugin,store_io,
history_catalog}.dart`, `packages/tina_sqlite/lib/src/{database,
entry_log,json_lines}.dart`, `packages/libraries/tina_wasm/lib/src/
{wasi_session_store,wasm_persistence_plugin,preloaded_settings_backend,
wasm_process_port}.dart` and `bin/{engine,tui}.dart`,
`packages/plugins/tina_dynamic_context/lib/src/{context_plugin,
context_file_mirror,context_settings}.dart`,
`packages/plugins/tina_subagents/lib/src/subagents_plugin.dart`,
`packages/plugins/tina_channel/lib/src/{channel_watcher,
sqlite_channel_store}.dart`, `packages/classification/lib/
{category_store,src/input/adaptive_classifier}.dart`,
`packages/plugins/tina_index/lib/store.dart`,
`packages/tina_console/lib/src/{screen,input_log,paste_audit,
conversation_panel}.dart`, `packages/plugins/tina_chat_tui/lib/src/
chat_tui.dart`, `host/src/{runner,tina_process,tina_term}.rs`,
`tool/ci/run_release_smokes.py`. Measurement scripts:
`/tmp/measure_sqlite_append.py`, `/tmp/tail_bench.dart` (not committed).
