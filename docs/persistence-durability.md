# Session persistence and startup

Session persistence uses WAL. The session store's own connection sets
`synchronous=NORMAL` (since 2026-12-15, "Durability level" below); every other
tina store keeps `synchronous=FULL`, the library default, set explicitly on
every connection. File-backed stores refuse to open if SQLite does not enter WAL
mode. In-memory test stores use SQLite's `memory` journal mode.

An append returns after its transaction commits. A failed transaction rolls
back the whole batch and database failures poison the connection. The
persistence plugin also remembers serialization/save failures: later turns
cannot skip the missing entries and continue as if they were saved.

The database schema, entry JSON and session-local sequence numbers are
unchanged. Existing stores need no migration.

## Durability level

`openTinaDatabase` takes a `synchronous` level ([`TinaSynchronous`] in
`packages/tina_sqlite/lib/src/database.dart`), FULL by default, set on every
connection (it is not a persistent file setting). The matrix:

| Store | Connection | Level | Why |
| --- | --- | --- | --- |
| Session/persistence (`SessionStore.open`) | `log_registry` | **NORMAL** | Append-only log; a power loss may drop the turns since the last WAL sync, which are then replayed — and may have had side effects (below) |
| Channel store (`sqlite_channel_store.dart`) | messages, deliveries | FULL (default) | a checkpoint or a delivered message is something the user was told happened |
| Memory store (`sqlite_memory_store.dart`) | | FULL (default) | same |
| Command approvals, path grants, classification | files, not SQLite | — | atomic temp + fsync + rename |

The contract under WAL, both levels: the database is consistent after any
crash — a reader sees committed transactions whole, never a half-written one.
What differs is what a crash can lose:

- **FULL** — a successful write has synced its WAL: what the process saw as
  committed is on the disk. A power loss moments later loses nothing.
- **NORMAL** — a successful write is committed as the OS has it. Any
  **process** crash (`kill -9` included) loses nothing: the pages are the
  OS's, not the process's. A **power loss** or OS crash may lose the
  transactions committed since the last WAL sync — under NORMAL, SQLite
  syncs the WAL only at checkpoints, and between them the data rides on
  the OS's dirty-page writeback (about 30 s on Linux), so the loss can
  span several **completed** turns, not only the one in flight. For this
  insert-only log it is still a suffix of whole entries, never a hole:
  `checkGaps` passes, the earlier entries stay readable, and a resume
  replays from the last recorded entry. The difference from FULL is the
  width of the window — completed turns, not microseconds — and so also
  what those turns did: their remote side effects (a git push, a PR
  comment, an HTTP call, a channel post) happened while their record did
  not, so a resumed agent may repeat them. Under FULL only an unfinished
  turn could be lost this way.

**One cross-store case, where the damage does not look like a mid-turn
crash.** The channel store keeps FULL, and `ChannelWatcher.acknowledge()`
saves pending → recent there after a turn completes. After a power loss
that acknowledgement can survive while the session log lost the very turn
that received the messages: on resume they appear only under "Recent
channel messages" (trimmed to the message budget), never again as "New
messages addressed to you". Nothing is corrupt, but the record of the turn
is gone while its consequence in another store is kept. The remedy,
recorded as a follow-up and not done here: a `PRAGMA wal_checkpoint` on
the session log before `acknowledge()` saves, so the log is at least as
durable as the acknowledgement.

Why: FULL costs an fsync per appended batch, the dominant per-entry write
cost of the session store — but both the cost and the protection it buys are
properties of the disk and the OS, not of SQLite. Per small commit, FULL
measured ~9 ms against ~0.1 ms for NORMAL on a Linux development container
(Python's `sqlite3`, same pragmas; `tina_sqlite/tool/perf/sqlite_batches.dart
bench` measures one level per run, chosen by its fourth argument). On a Mac's
internal APFS volume FULL cost 0.054 ms: macOS honours `fsync` without
`F_FULLFSYNC`, which SQLite does not request, so the drive cache was never
flushed — FULL was already weak against power loss there, and nearly free. On
an external T7, FULL cost 8.16 ms against NORMAL's 0.008 ms. The ~9 ms figure
is Linux-container and slow-external reality, not a constant: weigh NORMAL
against FULL on the target hardware, and check what its `fsync` actually
guarantees. Tests:
`packages/tina_sqlite/test/database_test.dart` pins the default and the
override per connection (memory included; the level is the connection's, not
the file's); `packages/plugins/tina_persistence/test/store_durability_test.dart`
pins the session store's connection at NORMAL, another opener of the same
file at FULL, and append + close + reopen reading every entry back in order
with no gaps. The recovery harness (`tool/sqlite_recovery_test.py`) kills a
writer around COMMIT at both levels and verifies atomic recovery.

## Ownership

- `AgentLoop` owns the in-memory event log, sequence numbers and generic
  synchronous notifications. It works without a persistence plugin.
- `PersistencePlugin` owns restoration, registration, metadata, its store
  connection, subscription and shutdown.
- `SessionStore` maps session metadata and entries into the shared log table.
- `TinaEntryLog` owns generic append transactions, with no session knowledge.

Settings restoration before plugin construction and persistence restoration
still read independently. There is no shared cross-plugin session loader.

## Single writer

A store opened for writing takes the store's **writer lease**
(`tina_persistence/lib/src/writer_lease.dart`): a sidecar file
`<store>.writer-lock` holding the holder's pid, start time, host and a
heartbeat, refreshed every 5 s by one ~150-byte rewrite (temp file renamed
over; never a store write). A second **process** opening the store for
writing is refused with those facts and the way forward — close the other
tina; a lease whose holder is gone is reclaimed automatically — and no
override flag exists: a live lease is never stolen. Readers (`readOnly:
true`: session listing, picking, settings replay before the writer opens)
take no lease and keep working while a tina runs. Parent and child sessions
open their own connections to one file in one process; the child joins the
lease its parent took, and the last connection to close releases it.

A lease goes stale after three cadences without a heartbeat (15 s), or at
once when the holder's pid is provably gone on the same host (`/proc` on
Linux; elsewhere age alone decides — a pid means nothing across hosts).
The next open reclaims a stale lease, names the dead holder
(`SessionStore.reclaimedLease`), and the persistence plugin records the
reclaim in the session log and as a session notice. A holder that was
deposed while its heartbeat lapsed (a suspended machine) finds out on its
next beat: it never writes over the new holder, and its link is poisoned —
its next append fails loudly instead of becoming a second writer. A killed
holder's lease file is as durable as the store's own NORMAL-mode tail: the
OS holds the bytes through `kill -9`, and a power loss can only make the
lease *unreadable* (treated as no lease) or *stale*, never falsely fresh.

The wasm session store (`WasiSessionStore`) takes no lease yet: it loads
the whole log at open and flushes it at shutdown, so its two-writer
failure is a whole-file clobber rather than duplicate rows — a lease
there is the follow-up in `tin-lse2`'s ticket, writing the same file.

## Slice recovery (gaps and duplicates)

A session's rows must read `seq` 0, 1, 2, … in store order. A row that
jumps **ahead** is a gap (entries missing); one that repeats or goes
**back** is a duplicate (two writers appended their own counters — the
case the lease above now prevents). Resume no longer refuses either.
`checkSlice` names the state and the first irregularity; everything from
that row on is dropped and the longest clean prefix is kept:
`recoverSlice` appends **one** recovery marker row (`tina.recovery`: the
session, the first dropped rowid, how many, which kind) in one
transaction, and every reader — `readEntries`, `checkGaps`, `list`'s
entry counts, the wasm line reader — honors it. Nothing is deleted: the
log stays insert-only, the dropped rows stay for an auditor (a reader
that does not know the marker still sees them and refuses, which is the
safe direction), and a crash during recovery leaves either the
irregular slice intact (the next open recovers again) or the recovered
one — never half. New entries continue the prefix's run after the marker.
The persistence plugin records the recovery as a session notice and as
a `recovery` state entry in the session's own log. Refusal is the last
resort: a slice whose **first** row is already irregular has no clean
prefix and the resume fails, naming it. The history search reads rows
directly and does not know markers: a dropped row can still surface in a
search result, as the real (if disowned) history it is.

## Commit boundaries

| Boundary | One FULL transaction contains |
| --- | --- |
| Start a turn, before any preparation/input hooks | `TurnStarted`, raw `InputRecorded`, plus registration if this is a new session |
| After input preparation, before a provider request | Processed user `MessageAppended` |
| Input rewrites or other plugin state | Each synchronous append at its existing boundary |
| Before executing tools | Assistant message containing the tool requests |
| After each tool | Its result, before the next tool or provider call |
| Complete an ordinary assistant response | Final assistant message and `TurnEnded` together |

No transaction spans a model request, tool execution or arbitrary async hook.
Completion is committed before end hooks and before returning an outcome.
Streamed text remains provisional until the final append succeeds. On write
failure the in-memory log can contain entries absent from disk; the failure is
surfaced, and that persistence plugin refuses further saves.

For an ordinary first turn, data commits before the first provider call fall
from four to two. A resumed turn falls from three to two. These counts exclude
schema creation, mounting activity and additional entries produced by plugins.

Enabling persistence after in-memory activity saves registration and all
existing history in one transaction. Subscription replay never re-appends
those entries. Registration is marked saved only after COMMIT succeeds.

## Listener contract

`subscribeBatches` receives an immutable list with consecutive sequence
numbers; the entire batch is already visible in `loop.log`. Existing entries
arrive as one replay batch. Empty logs produce no replay callback.

Batch subscribers run before per-entry observers. `subscribe` retains ordered
per-entry delivery through an adapter. Each subscriber queues deliveries, so a
re-entrant append drains its older pending entries before newer ones. This can
re-enter the same callback. Subscribing during notification replays a snapshot;
it does not duplicate the batch already being delivered. Unsubscribing drops
pending callbacks for that subscription.

Callbacks finish synchronously and propagate failures. They must not start an
unawaited save and return. Catching an error from a nested append does not hide
it from the enclosing append. A failed replay removes its subscription.

## Reproducing measurements and recovery checks

```sh
(cd apps/tina_cli && dart pub get && dart build cli -t tool/perf/startup_stages.dart -o build/perf/stages)
python3 apps/tina_cli/tool/startup_bench.py --dart /path/to/dart --runs 5
(cd packages/tina_sqlite && dart pub get && mkdir -p build/perf && dart run tool/perf/sqlite_batches.dart bench build/perf/transactions.db)
python3 packages/tina_sqlite/tool/sqlite_recovery_test.py --dart /path/to/dart
```

The startup driver owns a localhost HTTP stub and isolates HOME, workspace,
configuration and store. It calls the real `runCli` and assembly path without
extra configuration loads or store opens. Resume samples each copy the same
closed seed database; history does not grow between samples. JIT and AOT
results are separate. AOT uses `dart build cli` to include native assets.

Parent monotonic timestamps start before process creation and end when stage
markers arrive through a pipe. They include runtime/JIT launch and pipe
delivery latency. Child monotonic timestamps measure the actual stage work,
including the settings replay read. The first stream event and first nonempty
text delta have separate markers. Headless stdout otherwise prints only after
the turn, so it is not used as a first-token measurement.

The small isolated benchmark counts transaction-ending WAL frames at ready and
at the first provider call, excluding schema/startup commits. This diagnostic
assumes no checkpoint/reset between those observations and is not a production
WAL reader. The heartbeat reports the largest event-loop gap from `main`
through completion, including synchronous assembly work. Filesystem caches are
warm; this is not a cold-disk benchmark. Run comparisons without other builds
or writers competing for the same storage.

Recovery checks compile a disposable writer once, kill its process group
before COMMIT and after the append acknowledgement — at FULL (every store's
default) and at NORMAL (the session store's) — then verify atomic recovery
and `integrity_check`. Two concurrent writer processes also verify attribution
and sequence order. These tests cover process crashes, not an OS crash or power
loss, which is the one case where NORMAL differs from FULL (above). FULL
retains SQLite's sync contract and its dependence on the filesystem and
hardware; nothing here enables macOS `fullfsync`.

The implementation remains synchronous. An isolate would require ordered,
awaitable acknowledgements and explicit failure/drain handling within the
persistence plugin. It can reduce UI blocking but cannot remove the need to
wait for a durable commit. It should be evaluated separately with representative
large histories and slower storage.

## Local measurements, 2026-10-11

On this macOS arm64 workspace filesystem, using SQLite 3.53.4 and the local
stub, these are median milliseconds from the parent process clock. The
baseline uses the original individual FULL transactions. Both versions include
the same pre-existing workspace changes and startup instrumentation. JIT has
three samples per mode/version; AOT has five baseline and three final samples.

| Launch | Ready, before → after | First text, before → after | Pre-request data commits |
| --- | --- | --- | --- |
| JIT fresh | 4055.8 → 3706.6 | 4190.6 → 3816.5 | 4 → 2 |
| JIT resume | 3911.5 → 3871.1 | 3990.4 → 3945.1 | 3 → 2 |
| AOT fresh | 42.5 → 44.5 | 67.1 → 56.7 | 4 → 2 |
| AOT resume | 36.1 → 34.9 | 55.0 → 49.5 | 3 → 2 |

These small samples on a shared development machine are descriptive, not a
performance threshold. The JIT runs remain dominated by launch/compilation and
their timing variation cannot be attributed solely to batching. Assembly
readiness is largely unchanged for AOT, as expected: batching reduces writes
after the assembly is ready. Median maximum heartbeat gaps for AOT fell from
44.7 to 34.9 ms fresh and 32.4 to 28.9 ms on resume; these include assembly and
do not isolate fsync time.

The focused transaction probe alternated 100 samples of each mode on one FULL
WAL connection. Four individual commits took 19.28 ms median; the equivalent
two commits took 8.68 ms. Worst samples still varied substantially (52.35 and
61.01 ms). No durability setting was relaxed to obtain these results — they
predate the session store's NORMAL level and are FULL's numbers; the batching
they measured is unchanged by it.

Validation: 421 tests across the supported engine, storage, provider and related
plugin suites passed, as did architecture checks, the crash/concurrent-writer
checks and both full CLI PTY smoke tests. The final listener failure refinement
also passed all 127 engine/persistence tests, and the final rollback refinement
passed all 33 SQLite tests. Analysis of changed Dart code is clean. The TUI unit
suite has 344 passes and four existing approval-panel failures; all four were
reproduced using the original engine, persistence and SQLite code in an isolated
copy. The deferred workflows package is outside the root dependency graph and
was excluded from the supported-package run.
