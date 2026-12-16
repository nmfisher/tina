---
id: session-store-synchronous-normal
status: closed
deps: []
links: []
created: 2026-12-15T00:00:00Z
type: chore
priority: 2
assignee: Nick Fisher
tags: [sqlite, persistence, durability, write-amplification]
---

# The session store runs `synchronous=NORMAL`; every other store keeps FULL

Branch: `asb/session-normal`, cut from `origin/main` (`7da301aa`, Release
v0.10.32). One code commit (`2efea97b`) plus this report. Nothing pushed.
Approved after the antigravity-1641 parity review's measurement (8.7 ms →
0.08 ms per small commit; that review is `.tickets/antigravity-1641-parity-
review.md` in the #118 worktree, not yet committed); the change is scoped
exactly as discussed.

## What changed

- **`packages/tina_sqlite/lib/src/database.dart`** — `openTinaDatabase`
  takes a `synchronous` level, `TinaSynchronous.full` by default, so every
  store that does not ask keeps today's behavior. The enum's doc comment
  is where the durability contract lives (below). The old comment ("a
  successful write acknowledges the FULL commit") is replaced by it.
- **`packages/plugins/tina_persistence/lib/src/store_io.dart`** —
  `SessionStore.open` passes `TinaSynchronous.normal` (`SessionStore.
  synchronous`); the library doc and `append` say so. A read-only
  `synchronousPragma` exposes what the connection actually holds, for
  the tests.
- **Tests** — `tina_sqlite/test/database_test.dart` (the default and the
  override per connection) and the new `tina_persistence/test/
  store_durability_test.dart` (the session store's connection, another
  opener of the same file, append + reopen).
- **Recovery harness** — `tina_sqlite/tool/perf/sqlite_batches.dart`
  accepts an optional fourth argument `normal`; `tool/sqlite_recovery_
  test.py` runs its SIGKILL-around-COMMIT check at both levels.
- **`docs/persistence-durability.md`** — a "Durability level" section
  with the matrix and the contract; the opening sentence no longer says
  FULL is set on every connection; the 2026-10-11 measurements are marked
  as FULL's numbers (nothing was relaxed for them, and the batching they
  measured is unchanged).

Nothing else calls the override: the channel store
(`sqlite_channel_store.dart:42`) and the memory store
(`sqlite_memory_store.dart:35`) open with the default and are untouched.

## The pragma matrix (store × mode)

| Store | Medium | Connection's `synchronous` | Why |
| --- | --- | --- | --- |
| Session/persistence — `SessionStore.open` | SQLite, WAL | **NORMAL** (was FULL) | insert-only log; a power loss may drop the turns since the last WAL sync — replayed on resume, and their side effects may repeat (corrected at the PR #121 review, D1) |
| Channel — `sqlite_channel_store.dart` | SQLite, WAL | FULL (default, unchanged) | a checkpoint or a delivered message is something the user was told happened |
| Memory — `sqlite_memory_store.dart` | SQLite, WAL | FULL (default, unchanged) | same |
| Command approvals, path grants, classification | files | — | atomic temp + fsync + rename under a lock |
| History reader — `history_reader_io.dart:16` | SQLite, read-only isolate | `query_only`; reads only | no writes to make durable |

The level is a **connection** setting, not a file setting: the session
store's choice cannot leak into anyone else's writes on the same file
(pinned by a test that opens the session file a second time with the
default and reads FULL).

## The durability contract (stated in `TinaSynchronous`'s doc)

Both levels run under WAL, so in both a database is **consistent after
any crash**: a reader sees committed transactions whole, never a
half-written one. They differ in what a crash can lose.

- **FULL** — a successful write acknowledges the commit including its WAL
  sync: what the process saw as committed is on the disk, and a power
  loss moments later loses nothing. An fsync per commit.
- **NORMAL** — a successful write acknowledges the commit as the OS has
  it. Any **process** crash (`kill -9` included) loses nothing: the pages
  are the OS's, not the process's. A **power loss** or OS crash may lose
  the transactions committed since the last WAL sync — under NORMAL,
  SQLite syncs the WAL only at checkpoints, and between them the data
  rides on the OS's dirty-page writeback (about 30 s on Linux), so the
  loss can span several **completed** turns, not only the one in flight.
  For this insert-only log it is still a suffix of whole entries, never a
  hole: `checkGaps` passes, the earlier entries stay readable, and a
  resume replays from the last recorded entry. The difference from FULL
  is the width of the window — completed turns, not microseconds — and so
  also what those turns did: their remote side effects (a git push, a PR
  comment, an HTTP call, a channel post) happened while their record did
  not, so a resumed agent may repeat them. Under FULL only an unfinished
  turn could be lost this way. (This bullet was corrected at the PR #121
  review, D1; it had said the loss was one replayed turn, "the shape a
  mid-turn crash already leaves".)

One cross-store case where the damage does *not* look like a mid-turn
crash (D2): the channel store keeps FULL, and `ChannelWatcher.acknowledge()`
saves pending → recent there after a turn completes — after a power loss
that acknowledgement can survive while the session log lost the turn that
received the messages, which then appear only as "Recent channel messages".
Follow-up recorded, not done: `PRAGMA wal_checkpoint` on the session log
before `acknowledge()` saves.

Acceptable for NORMAL: an append-only log whose tail is cheap to lose —
where the turns since the last WAL sync are replayed and their side
effects may happen twice. Not acceptable: anything a user was told is
saved (a grant, a consent, a setting, a channel checkpoint) — those keep
FULL.

## Measured

The package's own probe (`tool/perf/sqlite_batches.dart bench`: four
individual commits per sample, or two batched; 100 samples each; JIT on
this container, SQLite 3.53.4, WAL, same vendored build the tests use):

```text
synchronous=2 (full):  individual median=33.65 ms  batched median=16.84 ms  individual p90=38.83 ms
synchronous=1 (normal): individual median=0.51 ms  batched median=0.27 ms  individual p90=0.90 ms
```

66× on the individual path (the persistence plugin commits per appended
batch), 62× on the batched path. The review's Python figures (8.7 ms →
0.08 ms) were the same ratio at smaller payloads; these are the real
store's.

Crash recovery at both levels — the harness kills the writer's process
group around COMMIT and reads the file back:

```text
before commit, synchronous=FULL: integrity and atomic recovery passed
after commit, synchronous=FULL: integrity and atomic recovery passed
before commit, synchronous=NORMAL: integrity and atomic recovery passed
after commit, synchronous=NORMAL: integrity and atomic recovery passed
concurrent writers: 2,000 entries, ordered and intact
```

(The `before` / NORMAL case was added at the PR #121 review so every
mode × level combination runs.)

"At NORMAL: every acknowledged commit (1 001 entries) is readable after
the SIGKILL and `integrity_check` is `ok`" — the process-crash half of
the contract, measured. The power-loss half cannot be measured here; it
is SQLite's documented WAL behavior and the reason the level is confined
to the one store whose tail is replayable.

## Test output

```text
$ (cd packages/tina_sqlite && dart test)
00:03 +42: All tests passed!
$ (cd packages/plugins/tina_persistence && dart test)
00:04 +67: All tests passed!
$ (cd packages/plugins/tina_persistence && dart test test/store_durability_test.dart -r expanded)
00:00 +1: the session store connects with synchronous=NORMAL
00:00 +2: the level is the connection's, not the file's: another opener is FULL
00:00 +3: append, close, reopen: every entry, in order, no gaps
00:00 +4: a second session interleaved into the same file survives too
00:00 +4: All tests passed!
```

Negative control: with `SessionStore.synchronous` set back to `full`, the
first durability test fails (`Expected: <1> Actual: <2>` and the constant
assertion) — the test reads the live connection's pragma, not the
constant alone. `dart analyze` clean in both packages. The pre-existing
`batch_durability_test.dart` (commit ordering through a real `Host`,
injected write failures, parent/child interleaving) runs unchanged on the
NORMAL store and passes.

## What did not change

The commit boundaries (`docs/persistence-durability.md`, "Commit
boundaries"), the poison-pill behavior, the schema and entry JSON, the
JSON Lines twin, and every other store's connection. Existing stores need
no migration: the pragma is set at open on every connection.

## Reproduce

```sh
(cd packages/tina_sqlite && dart test)
(cd packages/plugins/tina_persistence && dart test)
# measurements (the package's own probe, both levels):
python3 - <<'PY'   # or run tool/perf/sqlite_batches.dart bench by hand
import json, os, statistics, subprocess, tempfile
dart = 'dart'
with tempfile.TemporaryDirectory() as t:
    for level in ['full', 'normal']:
        out = subprocess.run([dart, 'run', 'tool/perf/sqlite_batches.dart', 'bench',
                              os.path.join(t, level + '.db'), 'unused', level],
                             cwd='packages/tina_sqlite', capture_output=True,
                             text=True, check=True).stdout
        r = json.loads(out.strip().splitlines()[-1])
        print(level, statistics.median(r['milliseconds']['individual']), 'ms')
PY
# crash recovery at both levels (builds the disposable writer):
python3 packages/tina_sqlite/tool/sqlite_recovery_test.py --dart $(command -v dart)
```

## Review round — PR #121 (Nick): approve once docs fixed

One commit per finding; nothing pushed. **This branch's history was
rewritten, as the review asked (scope nit):** the harness-complaints
triage (`b28a6751`) did not belong here — it is #122's reference — and was
cherry-picked onto `asb/headless-quick-wins` as `3b327937` (that branch's
ticket now points at it), then dropped from here; the parity-review commit
was replayed as `19f7a593`. The branch is now: the pragma change
(`2efea97b`), this ticket (`204c608c`), the parity review (`19f7a593`) and
the fixes below.

| Finding | Commit | What changed |
| --- | --- | --- |
| **D1** lost tail understated | `06bcfc4f` | `docs/persistence-durability.md` (matrix row + NORMAL bullet), the `TinaSynchronous` doc and the session store's library doc: the window is *the turns since the last WAL sync* — several completed turns, not one — and their remote side effects may repeat. New wording below. |
| **D2** channel-store asymmetry | `1a433f39` | A paragraph under the pragma matrix: the channel store's FULL `acknowledge()` can outlive a NORMAL session log's lost turn; the messages then show only as "Recent channel messages". The remedy — `PRAGMA wal_checkpoint` on the session log before `acknowledge()` saves — is recorded as a follow-up and **not** implemented. |
| **D3** disk dependence | `fbe418c2` | The "Why" paragraph and the FULL bullet: cost and protection of FULL are the disk's and the OS's — Linux container ~9 ms vs ~0.1 ms; macOS internal APFS FULL 0.054 ms (`fsync` without `F_FULLFSYNC`, so the drive cache was never flushed — FULL already weak against power loss there, and nearly free); external T7 FULL 8.16 ms vs NORMAL 0.008 ms. The paragraph's "`bench` prints both" became "measures one level per run". |
| **Nits** | `999d255c` | `sqlite_batches.dart`'s stale "same FULL connection" comment; `sqlite_recovery_test.py` runs `('before', 'normal')` so every mode × level combination is covered; `SessionStore.synchronousPragma` is `@visibleForTesting`; the durability explanation in `store_io.dart` is stated once (library doc) with the class and `append` docs pointing at it. |

**The lost-tail sentence, now** (`docs/persistence-durability.md`, NORMAL
bullet; the same substance in `TinaSynchronous` and the store's library
doc):

> A **power loss** or OS crash may lose the transactions committed since
> the last WAL sync — under NORMAL, SQLite syncs the WAL only at
> checkpoints, and between them the data rides on the OS's dirty-page
> writeback (about 30 s on Linux), so the loss can span several
> **completed** turns, not only the one in flight. For this insert-only
> log it is still a suffix of whole entries, never a hole: `checkGaps`
> passes, the earlier entries stay readable, and a resume replays from the
> last recorded entry. The difference from FULL is the width of the window
> — completed turns, not microseconds — and so also what those turns did:
> their remote side effects (a git push, a PR comment, an HTTP call, a
> channel post) happened while their record did not, so a resumed agent
> may repeat them. Under FULL only an unfinished turn could be lost this
> way.

**Confirmation of the move:** `asb/session-normal` no longer contains
`.tickets/harness-complaints-triage.md` (`git log origin/main..HEAD`:
`999d255c`, `fbe418c2`, `1a433f39`, `06bcfc4f`, `19f7a593`, `204c608c`,
`2efea97b`); `asb/headless-quick-wins` contains it as `3b327937`, with
`.tickets/headless-quick-wins.md` naming it as this branch's source.

**One thing to flag:** `@visibleForTesting` needed `package:meta`
(`^1.15.0`, resolved offline to the cached 1.18.1) declared in
`tina_persistence` — the first use of `meta` in this repository, and the
one new dependency this review adds.

**Verification:** `tina_persistence` analyze clean, 67/67;
`tina_sqlite` analyze clean, 42/42; the recovery harness at all four
mode × level combinations plus the concurrent writers (output above).
