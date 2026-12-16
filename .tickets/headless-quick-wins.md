---
id: headless-quick-wins
status: closed
deps: []
links: [harness-complaints-triage]
created: 2026-12-16T00:00:00Z
type: chore
priority: 2
assignee: Nick Fisher
tags: [headless, goals, cli, exit-codes, status-file, sandbox, harness]
---

# Quick wins from the harness triage: items 5, 6, 4, 10

Source: `.tickets/harness-complaints-triage.md` (on this branch — moved
here from `asb/session-normal` at the PR #121 review, where it did not
belong),
"Quick wins, ship first". Branch `asb/headless-quick-wins`, cut from
`origin/main` `7da301aa` (v0.10.32), one commit per item, in the triage's
order (4 records the codes 5 defines). Nothing pushed.

| Commit | Item | Files |
| --- | --- | --- |
| `b2891ae3` | 5 — exit code 1 ambiguous | tina_goals, tina_host, cli/pipes |
| `8f257d57` | 6 — 500-char limit silent | cli, cli_schema, tina_host contract, tina_goals cli |
| `18de24c0` | 4 — stop observable only by polling | `run_status.dart` (new), cli, cli_options |
| `20a2f4cc` | 10 — bwrap warning spam | tina_tools, cli |

## What a harness sees now

| Before | After |
| --- | --- |
| Every failed goal run exits 1 with "Goal was not achieved or completion could not be verified" | `0` achieved · `70` not verified or turn bound reached · `75` nothing judged (judge/provider failed; retry) · `69` a turn died mid-work · `65` invalid input at the operation boundary · `130` cancelled · `64`/`78` as before. The sentence on stderr names which, and carries the judge's words only when a verdict was reached. |
| A too-long `--goal` prints its reason to stderr and then the whole help text; stdout is empty | One line, `tina: --goal must be 1–500 characters (see --help)`, on stderr and — for a headless invocation — on stdout. A file/stdin that is not a goal is one line on both, without the `--help` pointer. |
| The goal text must fit in an argument or come over a pipe | `--goal @FILE` (sugar over `--goal - < FILE`). |
| The run's end is the exit code and nothing else | `<store>.status` (default `<cwd>/.tina/sessions.db.status`), written atomically as the run exits: `session, exit_code, state, stop_reason, reason, detail, turns, at`; removed when the next run starts. `--on-exit COMMAND` runs `/bin/sh -c COMMAND` with `TINA_EXIT_CODE, TINA_SESSION, TINA_REASON, TINA_STATUS`. |
| With no bwrap: the model reads a paragraph every prompt and echoes it; the user never gets a warning | One session notice per run — transcript in the TUI, stderr in headless (`tina: OS sandbox unavailable (bwrap not found on PATH): commands run unsandboxed. The permission gate still applies.`). The prompt keeps a clause: `OS sandbox: unavailable; approved commands run unconfined. The permission gate still applies.` |

## 5 — the goal run names how it ended

**Change.** `GoalsPlugin.runToGoal` returns `GoalRunResult{outcome, turns,
detail}` with `GoalRunOutcome {achieved, notAchieved, maxTurns,
judgeFailed, turnFailed, cancelled}` instead of a `bool`; the judge's
assessment is typed (`_Judgment {verdict, unchanged, failed, superseded}`)
so "nothing was judged" is distinct from "judged: no". The operation maps
the outcome onto `SessionResult` with a **typed reason key** and the
command prices each key (`goalExitCodes`); `cli.dart` stays plugin-agnostic:
`command.exitCodes[result.reason] ?? 1`.

- `tina_host`: `SessionResult.reason` (optional, machine-facing; `detail`
  stays the sentence). Carried through the 16 KB receipt bound and the
  pipes receipt — the key is emitted only when set, so every other receipt
  is byte-identical. `CliSessionCommand.exitCodes` is the command's price
  list.
- Invalid arguments at the operation boundary are a typed result
  (`goal/invalid` → 65), not an `ArgumentError` that reached the caller as
  its type name alone.
- Found on the way: `judgeGoal` read providers that emit both text deltas
  and the complete message **twice**, so the evidence doubled
  (`work remainsVERDICT: no — work remains`) — invisible until the result
  text started carrying the evidence. Deltas and the complete message are
  kept apart; the complete message wins.

**Decisions.**
- A typed `SessionResult.reason` over a keyed `detail` string: the triage
  offered both; a string prefix inside a human sentence is a hidden
  protocol. Cost: three one-line codec sites. Benefit: any operation can
  name its endings; any command can price them.
- The bound reached while the judge still reported progress is `70`, the
  same bucket as an unclear verdict — both are "a genuine verdict after
  the work" — with its own key (`goal/max-turns`) so the status file can
  tell them apart.
- A turn that ends `cancelled` by the session (new input mid-turn, a
  plugin's `requestStop`), a goal replaced under the run, or the plugin
  closing mid-run all end as `cancelled` (130) — the run was interrupted,
  nothing is claimed about the work. Any other early end is `turnFailed`.
- `65` applies only at the operation boundary (an API caller); the CLI's
  own parse-time validation keeps `64` EX_USAGE, which is the right BSD
  code for a bad command line.

**Tests.** `operations_test` pins each outcome → reason → code: unclear 70
with the judge's words, unparsable and thrown judge 75 (nothing recorded),
dead turn 69 with no judge call, bound 70; `reason == null` for achieved and
cancelled; invalid input typed. `goals_test` pins a delta+complete answer
read once. `headless_test`'s three pinned `1`s become 70/69/75;
`cli_sandbox_test`'s denied-command `1` becomes 70. `tina_host`'s receipt
bound keeps the reason; pipes protocol and connection carry the key.

## 6 — one line, both streams, `--goal @FILE`

**Change.** A parse or validation failure is one line,
`tina: <reason> (see --help)`, on stderr and — when the raw words ask for
a headless run — on stdout too. `CliSchema.headlessInvocation` decides
that on the argument words (a flag of a plugin that supplies a session
command, or `--pipes`), because the value may be exactly what is wrong and
`sessionCommand` cannot select it. A `prepare` failure (stdin or a file
that is not a goal) is one line on both streams without the pointer.

`CliSessionCommand.prepare` takes an optional `readFile` next to
`readStdin`: the CLI owns the process, reads the file before the session
exists and turns an unreadable one into a usage error with the OS's reason;
the command only asks. `--goal @FILE` uses it; the parse-time validator
leaves `-` and `@…` to `prepare`, which names the source in the message
(`--goal @goal.txt must be 1–500 characters`). Help, README and
ARCHITECTURE say so.

**Decisions.**
- `@FILE` is the CLI's to read, not the plugin's: `tina_goals.dart`
  exports its `cli.dart` into whatever compiles the package, and the
  plugins that build for wasm keep `dart:io` behind conditional imports.
  An optional named parameter on the existing function type kept every
  other command and test fake source-compatible.
- The `--help` pointer is for command-line errors only. For an input that
  is not a goal, help is not the remedy.
- The triage's caveat held: the reason *was* printed (stderr) before the
  help dump. The fix is the shape, not the check.

**Tests.** `cli_schema_test` pins `headlessInvocation` on valid, invalid
and `--flag=value` words and its refusals; `plugin_cli_test`'s fake command
reads an `@FILE` through `readFile` (0) and an unreadable one is 64 with
nothing built; `headless_test` runs `--goal @FILE` end to end (same text as
stdin; a too-long file and a missing file are 64) and a subprocess whose
stdout is exactly the one line and whose stderr carries it without
`usage: tina`.

## 4 — `<store>.status` and `--on-exit`

**Change.** `apps/tina_cli/lib/src/run_status.dart`. At the headless
command's exit point — after the last output line, before the process
exits — the run's end is written atomically (same-directory temp, renamed
onto the target) to `<store>.status`; the next command run removes the
previous status before it submits. `--on-exit COMMAND` runs the hook at the
same moment with `TINA_EXIT_CODE`, `TINA_SESSION`, `TINA_REASON`
([RunStatus.why]: the typed reason, else the stop reason, else the state)
and `TINA_STATUS` (the file's path, for everything else). Neither may
change the exit code; both report failures on stderr and are otherwise
swallowed.

**Decisions.**
- Delete-on-start rather than rotate: the status is a one-shot signal for
  the run a harness just launched; a harness wanting history has the
  session log. A usage error starts no run and leaves the previous file —
  the `64` is the signal then (pinned).
- `turns` is the number of `TurnEndedEntry` records in the session log at
  exit: the run's own for a fresh session, earlier ones included under
  `--continue`/`--resume`. The operation's own count does not cross the
  result boundary; the log does, and the field is documented as the log's.
- The status is written on the normal exit paths only. A crash before the
  exit point writes nothing; the exit code is the signal then.
- `--on-exit` is awaited for **at most 5 s** — not fully detached (a hook
  that fires a notification finishes in milliseconds and ordering is worth
  having), never longer (a stuck hook cannot hold the exit). A cancelled
  timer, not `Future.timeout`, whose timer would otherwise outlive a quick
  hook and delay the exit by the whole limit. The hook's output goes to
  stderr so stdout stays the run's own. `/bin/sh -c`, the shell the bash
  tool uses. Session commands only: `--pipes` keeps its own shutdown
  protocol.

**Tests.** `run_status_test` (new): path, whole-file write and replacement
with no temp left behind, `why` precedence, clearing, the hook's
environment, that a failing hook is not fatal, the bounded wait, that a
quick hook returns at once, and status-then-hook ordering with
`TINA_STATUS` readable. `headless_test` reads the status after 0/70/75
runs (fields and `turns`), checks the hook's capture, that a usage error
leaves the previous status, and that `--on-exit` without `--goal` is 64.

## 10 — the sandbox warning reaches the user once

**Triage correction.** `_warnOnce()` is not dead code: it runs at the
first pass-through run (`OsSandboxRunner.run`) and is tested there. What
was missing was a listener: `ToolsPlugin` passed no `onWarn`, so the
notice only ever reached the model, inside that first command's captured
stderr — never the user.

**Change.** `ToolsPlugin` wires `onWarn` to the mode policy's terminal,
the channel its other user-facing notes use (`mode: auto`, classifier
verdicts): one transcript line per run. The pass-through prompt becomes a
standing clause without the reason (the reason lives in the warning, for
the user). The headless command path prints session notices to stderr as
they arrive, so the warning — and a skipped plugin's note — reaches a
harness that has no transcript; notices never go to stdout.

**Decisions.**
- The reason is dropped from the prompt on purpose: the model read it every
  turn and echoed it (the spam); the warning carries it once.
- Notices to stderr in headless is the smallest sliver of item 3 that makes
  this warning observable; it is not the event file.
- Pass-through behaviour and `UnavailableBehaviour` are untouched; the
  `--no-sandbox`, bwrap and sandbox-exec descriptions are untouched.

**Tests.** `os_sandbox_runner_test` pins both clauses;
`headless_test` runs a goal whose model calls `bash` once under the
production probe's verdict for the host: with no backend (this container)
stderr carries the warning exactly once, with one (CI) none.

## Verification

Analyze clean in every touched package (`tina_host`, `tina_goals`,
`tina_tools`, `tina_cli` + `analyze_native_legs`).

| Suite | Result |
| --- | --- |
| tina_host | 108/108 |
| tina_goals | 24/24 |
| tina_tools | 317 passed, 13 skipped (as before) |
| tina_cli `headless_test.dart` | 5/5 |
| tina_cli `pipes_protocol_test` + `pipes_connection_test` | 16/16 |
| tina_cli `run_status_test` | 8/8 |
| tina_cli `cli_schema_test` + `plugin_cli_test` | 7 passed, 1 skipped (as before) |
| tina_cli `cli_sandbox_test` | 3/3 |
| tina_cli, whole package, `dart test -j 4` | 576 passed, 5 skipped, 4 failed → 1 real (`cli_sandbox_test`'s pinned `1`, folded into item 5), 3 environment: `process_launcher_test` and `headless_test`'s SIGINT case pass alone (load), `restart_terminal_test`'s `compiled-smoke` needs notcurses ("status does not identify notcurses" here; CI excludes the tag unless full) |

### Environment notes (this container, Dart 3.14.0)

- `headless_test`'s in-process persistence case failed twice on this
  container with `Failed to load dynamic library
  /tmp/dart_native_assets_*/lib/libsqlite3.so` — the test process's
  native-asset directory lacked the library once the subprocess case had
  run. Both times a second `dart test` process was running in the same
  package concurrently (the hook cache and asset directories are shared
  per package); in the six solo whole-file runs — on this branch and on
  the base commit — it never did, and a watch of `/tmp/dart_native_assets_*`
  during a solo run shows the directory intact throughout. The failing
  call is the store open at session assembly, before any code this branch
  changes runs. Not touched here; noted so the next person does not chase
  it through the headless code.
- The first `dart test` in a fresh worktree compiles SQLite from the
  vendored amalgamation while the first subprocess case compiles it again:
  ~20 s before the first assertion.
## Not in this PR

Items 1, 2, 3, 7, 8, 9, 11 and 12 of the triage; `--on-exit` for `--pipes`;
rotating status history; the image-side half of 9 and 10 (a real init and
`bubblewrap` in the harness image — no code). The remote TUI decodes
`SessionResult.reason` through the pipes codec but shows nothing for it
yet.

## Review round — PR #122 (Nick): two must-fix, two should-fix, five nits

One commit per finding, on top of the per-item commits; nothing pushed.
Verify-first: M1 and M2 were confirmed from the code before the edit and
M1 by a negative control; S1 and S2 were re-derived from the code before
editing (both as described).

| Finding | Commit | Fix | Test |
| --- | --- | --- | --- |
| **M1** `--on-exit` held the process open | `d3c936d9` | `runOnExitHook` starts the hook with pipes and streams its stdout/stderr bytes to stderr while it waits; at the limit it cancels the subscriptions and returns. The tracked child's exit port still holds the VM, so `bin/tina.dart` now flushes the stdio sinks and calls `exit(code)` instead of setting `exitCode` and letting the loop drain. | The review's bar: a real CLI process with `--on-exit 'printf …; sleep 8'`; exit measured from the status file's mtime (written the moment the hook starts) must be under 6 s (limit 5 s + 1 s); the hook's early output on stderr, none on stdout. Negative control with only `bin/tina.dart` reverted: 8 154 ms. |
| **M2** usage line on `--pipes` stdout | `1fd6b8fc` | The stdout copy of a usage error goes only to a session-command invocation, never when `--pipes` is among the words (stdout is the JSON protocol); stderr always has it. | Real process `--pipes --backend nope`: exit 64, stdout empty, the line on stderr. |
| **S1** status and hook skipped the failure paths | `5e3829b3` | The command block catches around the run: an exception writes the status with exit 66 (what the outer handler returns), `reason: internal-error`, the error as a bounded `detail`, runs the hook, then rethrows unchanged. | `plugin_cli_test`: a fake command's argument too large for the host to admit — `submitOperation` throws after submission — exits 66 with a status reading `66 / failed / internal-error` and a hook capture of `66 internal-error`. |
| **S2** `@…` captured goals starting with `@` | `245da75e` | `goalSource`: `-` stdin, `@@…` a literal leading `@` (exactly one removed), `@FILE` a file, else text; the parse-time check applies the text rule to the doubled form; `prepare` re-validates every source. Help and README state the rule and that a relative `@FILE` resolves against the process CWD, not `--cwd`. | New `tina_goals/test/cli_test.dart` (the four sources, the single-`@` removal, the parse-time rule); `headless_test` runs `--goal "@@alice's PR: fix the flaky test"` and sees the unescaped text as the first message. |
| **N1** stale `_pendingJudgment` | `a572b631` | `_pendingJudgment = null` before each `send`, so a turn that completes without starting a judge awaits nothing stale. | `operations_test`: run 1 ends in a failed judge; in run 2 the goal is cleared mid-turn, no judge is called, the run ends `cancelled` with no reason. Negative control without the reset: `failed`. |
| **N2–N4** | `8fe69ece` | N2: `writeRunStatus` says why a fixed `<path>.tmp` is safe (the store's lock rules out a second run on one store). N3: `GoalRunResult.turns` and `RunStatus.turns` each name the other and why they differ. N4: `headlessInvocation` documents the long-spelling rule. | — |

**Decisions in the round.**
- M1: an explicit `exit(code)` in `bin/tina.dart` for every run, not a
  conditional exit inside `cli.dart` when a hook lingers. `runCli` is also
  called in process by the test suites, and a conditional `exit` there
  would kill the runner; the main-level exit is the standard CLI shape,
  and nothing after `runCli` returns relies on the loop draining (the
  remote engine's stop is awaited inside session shutdown). Output is
  flushed first — `exit()` does not wait for the sinks.
- S1: exit-64 paths (a usage error, a failed `prepare`) start no run, so
  they write no status — the previous one is left — and run no hook; the
  64 is the signal. Stated in `--on-exit`'s help and the README.

**Verification after the round.** `headless_test` 7/7 (whole file, two
new real-process cases); `run_status_test` 8/8; `plugin_cli_test` with the
failure-path case; `cli_schema_test` unchanged; `tina_goals` 26/26
(`cli_test` new, `operations_test` 15/15); analyze clean in `tina_cli`
(+ native legs) and `tina_goals`.

## Follow-ups after approval (PR #122, Nick): two small, two smaller

Three commits on top of the review round; nothing pushed.

| Item | Commit | What changed | Test |
| --- | --- | --- | --- |
| **1.** a hook's last lines could be lost | `d2126b6d` | `runOnExitHook` stopped reading the moment `process.exitCode` completed; Dart can report the exit before the pipes have drained. After the exit it now waits for BOTH output streams to finish, bounded by what remains of the 5 s limit, then cancels. The wait is on `onDone` completers, not `asFuture`: a stream that finished before the exit is already complete, and `asFuture` on it never completes — a standalone probe hung silently on exactly that. The sink is a parameter so a test can capture the hook's bytes (default `stderr.add`, as before). | `run_status_test`: 200 000 lines written as fast as the pipe takes them are captured whole (last line `200000`); a hook that exits at once but leaves a child holding its stderr for half a second — the child's `late` line is read, and the function waited for it; the same shape with a 20 s child and a 400 ms limit returns at the limit with only `done`. 11/11. |
| **2.** a hook that outlives tina's reading can die by SIGPIPE | `10d74ea7` | **Choice: documented, not re-plumbed.** Once tina stops reading (the limit, or its own exit) the hook's stdout/stderr have no reader and its next write raises SIGPIPE; "left to finish on its own" holds for a hook that has stopped printing. The README and `--on-exit`'s help say so and give the shape — `cmd >/dev/null 2>&1 &` — rather than pointing the hook's output at a log file, which would add a path, a cap and a cleanup rule for a case the hook's author controls. | — |
| **Nits** | `c08b5216` | `internalExitCode` (66) replaces the two literals that had to agree — the status the failure path records and the outer handler's return — and the three startup-failure sites that share the meaning. `finished` is set BEFORE `finishRun`, so a `finishRun` that threw is not run a second time by the catch. | `plugin_cli_test` (the failure path still 66 / `internal-error`), `run_status_test`, `cli_schema_test`: 18 passed, 1 skipped as before. |

**Verification.** `headless_test` 7/7 (whole file), `run_status_test`
11/11, analyze clean. A note on the probe: a standalone reproduction of
the old tail (read until `exitCode`, then cancel) received all 40 MB of a
fast hook before the exit was reported on this container — the race did
not reproduce here; the fix follows the finding, and the new in-flight
test pins the drain path deterministically.
