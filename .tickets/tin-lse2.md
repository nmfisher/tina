---
id: tin-lse2
status: open
deps: []
links: []
created: 2026-12-18T02:16:53Z
type: bug
priority: 1
assignee: tina
tags: [persistence, session-store, lease, recovery, sqlite, wasm, headless]
---
# One writer per session store: a writer lease, and recovery for the slice two writers left behind

The session-gap/duplicate diagnosis, extended: **two agents shared one
session for two minutes; both appended with their own sequence counters;
the log now carries duplicate `seq`s**, and a resume of that session
refused it as "corrupt". Branch `asb/empty-completion-recovery` (continuing
after tin-3mpt), commits separated by concern: `f65953ff` (the lease),
`1660322c` (the recovery), this ticket last. Nothing pushed. Brief:
`/tmp/writer_lock_brief.md`.

> The brief says "extend the session-recovery `tin-*`". No such ticket
> exists in any worktree, remote branch or session store I can reach (the
> diagnosis session's store is not mine), so this is filed fresh, with the
> finding as the brief states it and as the code confirms it.

## Finding — what the code did

- `SessionStore.open` gave **every process** its own sqlite connection to
  the one file. WAL + `busy_timeout` serializes commits; it never says who
  the writer is. Each process's `AgentLoop` numbered its own in-memory log
  from the same resumed seed, so both appended `seq` N, N+1, … into one
  slice. Nothing refused the second writer.
- `checkGaps` reports a hole and a repeat as the same `StoreGap` ("no rows
  between a and b"), and `PersistencePlugin.openSession` threw
  `session X is corrupt: …` for either. Intact data, unusable without
  surgery — the user's only options were a new session or hand-editing the
  file.
- `run_status.dart`'s doc already relied on "the session store's lock (held
  for the run) rules out a second run on the same store". No lock existed.

## Commit A — the single-writer lease (`f65953ff`)

**Choice: a sidecar file, not a SQLite claim.** The store's own connection
must stay free for its per-batch `BEGIN IMMEDIATE` (a held `BEGIN
EXCLUSIVE` cannot share a connection with it; a second connection holding
the writer slot would block the first one's commits), and WAL readers in
other processes — session listing, the resume picker, history search — must
keep working while a tina runs; an exclusive claim would deny them.

- `<store>.writer-lock`, one JSON line: pid, start (when the holder took
  it), host, heartbeat (`LeaseHolder` codec in `session_store_api.dart`, so
  a wasm adopter writes the same bytes and the two honor each other).
- **Per process, not per connection.** Parent and child sessions open their
  own connections to one file; the child joins the lease its parent took
  (one heartbeat per path); the last to close releases it.
- **Heartbeat** every 5 s: one ~150-byte rewrite through temp + rename —
  tiny, gated on the store being open and the lease still being ours, never
  a store write (#1641's guard). Nothing is appended to the log for it.
- **Fresh → refuse** with the facts and the way forward: store path, holder
  pid, since when, host, heartbeat age; "close that tina first; if it has
  exited, wait 15s and run again — reclaimed automatically; no override
  flag, a live lease is never stolen." Surfaced by the CLI as
  `tina: SessionStoreException: …` at start (exit code 66 today).
- **Stale → reclaim**: three cadences without a beat (15 s, inclusive), or
  at once when the holder's pid is provably gone on the same host
  (`/proc` on Linux; a pid means nothing across hosts, elsewhere age alone
  decides). `SessionStore.reclaimedLease` names the dead holder — handed to
  the first store on the lease only, so children joining do not re-announce.
  The plugin writes a session notice and a `recovery` state entry
  (`kind: writer_lease_reclaimed`) into the session's own log, where a
  later resume reads it back.
- **Crash safety** matches the store's NORMAL mode: a killed holder's bytes
  are the OS's (`kill -9` never loses them; a power loss can only leave the
  file unreadable — treated as no lease — or stale, never falsely fresh).
  Liveness never depends on an unflushed store write.
- **Deposed holder** (a suspended machine, reclaimed meanwhile): its next
  beat finds a foreign lease, never writes over it, and every store on the
  lease is poisoned (`PoisonPillStore.poison`, new) — the deposed run's
  next append fails loudly instead of becoming the second writer.
- **Readers take no lease**: session listing (`persistence_seam_io`,
  `session_selection`, `channel_commands`) and the assembly's settings-replay
  pre-open now open `readOnly`; `PersistenceWiring.openStoreReadOnly` for
  injected compositions.

## Commit B — duplicate/gap slice recovery (`1660322c`)

- `checkGaps` keeps its shape; new `checkSlice` → `SliceCheck{state:
  clean|gap|duplicate, cleanRows, first irregular row…}` from one shared
  classifier (`classifySeqRun`): a row that jumps ahead of the run is a
  gap, one that repeats or goes back is a duplicate; the verdict is the
  **first** irregularity, which ends the longest clean prefix.
- `recoverSlice`: keeps the prefix, drops the rest by appending **one
  recovery marker row** (`tina.recovery`: session, first dropped rowid,
  count, kind) in **one transaction**; `null` on a clean slice; throws only
  when there is no clean prefix (the first row is already irregular) —
  "corrupt beyond recovery … refusing". The plugin calls it on every
  resume, so refusal is the last resort.
- **Durability tradeoff, stated**: marker, not delete. The log stays
  insert-only; the dropped rows stay for an auditor (a reader that does not
  know markers still sees the irregularity and refuses — the safe
  direction); storage is not reclaimed; recovery is atomic by construction
  (a crash leaves the irregular slice intact and the next open recovers
  again, or the recovered one — never half). Readers honoring it:
  `readEntries`/`readLog`, `checkGaps`, `list` (entry counts; the marker is
  the session's latest activity, like a details update), the wasm line
  reader (`liveWasmRows`, also used by the CLI's picker). New entries
  continue the prefix's run after the marker. Known gap: history search
  reads rows directly and does not know markers — a dropped row can surface
  in a search result, as the real (disowned) history it is.
- The resume tells the user ("recovered from duplicate sequence numbers
  (two writers appended to one session) — dropped 4 entries from row 12
  on; resumed from 2 clean entries") and records a `recovery` state entry
  (`kind: slice_recovered`, irregularity, after/from/dropped) in the
  session's log — persisted, and continuing the prefix's `seq` run.
- Wasm store: the same semantics over its JSON-lines log (`t: recovery`
  line, `from` key); the wasm plugin recovers on resume with the same
  notice and record.

## Subagents — what they do, what changed

Today a child conversation is its own session id in the **same** store
file, written by its own `PersistencePlugin` and `SessionStore` connection,
in the **same process** as its parent. Unchanged. What changed is that this
is now covered by the lease's unit — the process — so a child's connection
joins the parent's lease and the "never a second writer" principle holds by
construction. A child in another process never existed and would be refused
like any second process. Children's own slices are checked and recovered
independently of their parent's (a recovery of the parent drops only the
parent's rows).

## Verified locally

| Suite | Result |
| --- | --- |
| `tina_persistence/test/writer_lease_test.dart` (new, 12) | refusal with path/pid/start/host + way forward, nothing changed by it; 14 s refused / 15 s stale; another host by age only; dead holder reclaimed at once, deposed holder poisoned on its next beat without touching the new lease; heartbeat refreshes while idle, <256 B, no store rows; close releases; child joins / last releases; readOnly no lease; `:memory:` none; junk is no lease; through the plugin: `Host.resume` refused by a live holder, resumes after a dead one with the notice and the persisted record |
| `tina_persistence/test/slice_recovery_test.dart` (new, 12) | classifier (clean/gap/duplicate, irregular first row, missing seq); duplicated slice → prefix kept, 4 dropped, marker row, rows stay for an auditor, new entries continue, second recovery a no-op; gapped → same; a recovery drops only its own session's rows; no clean prefix refuses and changes nothing; one-row atomicity: reopen after is consistent, reopen before finds the irregularity intact and recovers then; through the plugin: resume keeps the prefix, notice names dropped count/row, record continues the run, a turn after resume persists clean; clean resume silent; no-prefix resume refused |
| `tina_persistence` full | 91 passed (67 existing + 24) |
| `tina_sqlite` | 42 passed (poison pill's new `poison`) |
| `tina_cli` full suite | 493 passed / 4 skipped / 1 failed — real `tina` processes taking and releasing the lease; the one failure is `restart_terminal_test` "default backend, ANSI fallback…", the TUI-needs-a-terminal failure an untouched checkout shows in this container |
| `tina_wasm` | 73 passed / 1 failed — `engine_registry_admin_test` loads `dart:_wasm`, the dart2wasm-only test blocked here as on #126 |
| analyze | clean in `tina_persistence`, `tina_sqlite`, `tina_cli`, `tina_wasm` |

## CI must confirm

- The suites above on the runner, and the wasm component compiles with the
  new API members (`reclaimedLease`, `checkSlice`, `recoverSlice`) — the
  wasm store takes no lease yet.
- **Live, the incident**: two `tina run` on one workspace concurrently →
  the second exits at start with the `tina:` message naming pid, start,
  host and "never stolen"; `kill -9` the first, start a third → it reclaims
  at once (Linux) with the reclaim notice, the `recovery` record in the
  session log, and `<store>.status` reporting the run normally.
- **Live, the recovery**: resume Nick's duplicated store on this branch →
  the notice names the dropped count and row, `checkSlice` is clean
  afterwards, and the session continues; `tina sessions list` while a run
  holds the store still lists (readOnly).
- macOS has no `/proc`: a killed holder is reclaimed after 15 s, not at
  once — confirm the wait is acceptable for the harness (a `kill -0` probe
  would close the gap if not).

## Follow-ups (not in these commits)

- The wasm store's lease: `WasiSessionStore.open` is async — take it there,
  same `<store>.writer-lock` format over the preopen, heartbeat by timer;
  its two-writer failure today is a whole-file clobber at flush.
- A dedicated exit code for "store in use" (today the start failure's 66).
- History search aware of recovery markers.
