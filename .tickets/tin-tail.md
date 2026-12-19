---
id: tin-tail
status: open
deps: []
links: [harness-complaints-triage, tin-m5ch, tin-tp0l]
created: 2026-12-20T10:00:00Z
type: chore
priority: 2
assignee: tina
tags: [tools, shell, read, processes, jobs, resume, wasm, mistral, headless]
---
# The tail: complaints 7, 8, 9, 11 and two chores

The four smallest triage items (`harness-complaints-triage.md`), each
verified on current main before anything was changed — the code had
moved since the triage — plus the never-running wasm test and the
Mistral JSON-mode live check. Branch `asb/tail-fixes` from main
`334c7f99` (v0.10.38 + #132). Six commits, one per item, nothing pushed.
Brief: `/tmp/tail_brief.md`.

| sha | item | what |
| --- | --- | --- |
| `42a64939` | 7 | the bash tool runs under `bash -o pipefail` where bash exists: a pipeline reports its failing stage; a SIGPIPE-cut producer is a note, never an error block; the approval economy reads one script in both request forms |
| `2b4cf8b4` | 8 | `read` names what a binary is: images refused honestly (format, size, dimensions where the header has them), other binaries with a hint, SVG returned as the text it is |
| `6467d847` | 9 | tina is a child subreaper on Linux: a command's orphans come to tina and are reaped, not collected under a PID 1 that never waits |
| `32c085d3` | 11 | background jobs are recorded in the session log; a resumed session reports what became of them with a live pid check; no re-attachment |
| `b4253f6e` | chore 1 | the admin registry test never ran anywhere — its pins move to a source-level test that does; the `wasm-runtime` exclusion goes |
| `f785c287` | chore 2 | `tool/mistral_json_mode_check.py`: one request, key from the environment only. **No key here — unverified** (below) |

## 7 — "every piped bash result warns about pipeline exit codes"

**Verified first.** Nothing in tina emits such text: no "pipefail",
"pipeline" or "exit status" string exists in `tina_tools`, `tina_mode`,
`tina_shell` or the system instruction; the bash tool ran
`/bin/sh -c` (`bash_tool.dart` `execute`), so a pipeline's exit code was
its last command's (`process_tool_base.dart` `processOutcomeResult`:
`isError: exitCode != 0`). The caveat Nick saw on every piped result was
the model's own, and the brief's "demote it" had no tina warning to
demote. Fixed at the root, with the one demotion the brief asked for:

- `bash_tool.dart` `resolve` (`:76`): with the new setting
  `tina/tools/pipeline_exit_codes` (`execution_settings.dart` `:91`,
  toggle, default on, Settings → Plugins; the tools plugin reads it per
  call, `tools_plugin.dart` `:191`) and `/bin/bash` executable
  (`isExecutableFile`, `:221`), the request is
  `bash -o pipefail -c <script>`; otherwise `/bin/sh -c` as before (a
  container without bash, or the setting off). `false | true` is 1.
  The tool description tells the model what a pipeline reports, so it
  has nothing to caveat about.
- `process_tool_base.dart` `:119–153`: under pipefail, bash reports the
  RIGHTMOST non-zero stage; a producer cut short by its consumer
  (`yes | head`, `find | head`, `cmd | grep -q`) ends by SIGPIPE (141)
  while every later stage exited 0 — reported as `exit code: 0` with an
  informational `note:` line, `isError: false`. Every other non-zero
  exit is what it was.
- `shell_request.dart` (new, `:22–50`): the approval economy reads one
  script in both forms — `<shell> -c <s>` and `<shell> -o pipefail -c
  <s>`: `approvalCommandText` keys on the script (`saved approvals keep
  matching`), the certified readers parse the script, the approval
  question describes the command. Exact approvals are per form: one
  re-approval if the setting is flipped.

Tests `pipefail_test` (16): the result and its demotion; the request form
with and without bash, a configured bash; the approval economy in both
forms; live under the real runner — `false | true` → 1, `(exit 141) |
true` → 0 with the note, the triage's `yes | head -1; false` → 1. One
finding written into the test: without the launch trampoline the Dart VM
ignores SIGPIPE and the child inherits that, so a literal `yes | head -1`
ends 1 with "Broken pipe" — a real failure, reported as one; in
production the trampoline restores the default disposition and the
SIGPIPE shape is what bash reports.

## 8 — the image refusal misleads

**Verified.** `read_tool.dart:79` refused any NUL-bearing file with
"File appears to be binary: $path"; nothing said tina cannot view
images. `binary_kind.dart` (new) reads the first bytes: PNG, JPEG, GIF,
WebP, BMP, ICO (`:61`; dimensions from the fixed headers where they
have one — PNG, GIF, BMP, WebP VP8X — "dimensions unknown" for JPEG and
ICO), PDF, ZIP (with the docx/xlsx/pptx/jar hint), gzip, zstd, tar, ELF,
PE, WebAssembly, SQLite. The read tool (`read_tool.dart:86`) then
answers: an image — "Image file (PNG image, 1280x720, 54.2 KB): <path>.
tina cannot view images: the read tool returns text only and this
session has no picture input. Retrying, renaming or converting the file
will not change that — describe it from its name or context, or ask the
user." (`imageRefusal`, `:170`; an error result, as before — the call did
not get what it asked for, but now it says why); another binary —
"Binary file (ZIP archive — also the container of …, 3.4 MB): <path>…
Inspect it with exec or bash (for example `file`, `unzip -l`,
`strings`)" (`binaryRefusal`, `:183`), an unrecognized signature says so;
an SVG — text: the markup is returned as numbered lines under a note
naming it as an image with its width/height (or viewBox) when written
plainly (`:114`). "BM" at offset 0 is a BMP only with the reserved word
zero, so a text file starting with "BM" stays text. No image viewing, no
routing to a vision model — that is the triage's deferred second leg.

Tests `binary_kind_test` (6): magic bytes and dimensions, the hints, the
honest refusals, the SVG path including an offset read, a text file that
merely mentions `<svg>`.

## 9 — 680 zombies

**Verified with two probes**, and the finding is not what the brief
assumed (the trampoline's `setsid` leaving tina's own children unreaped):

- tina's own children are always reaped — the Dart VM reaps every child
  it started, by pid, on SIGCHLD. What leaked is a command's
  DESCENDANTS that outlive their parent (Xvfb from a test runner, a
  build hook's compiler, `npm run dev &`): re-parented to the nearest
  subreaper ancestor, or PID 1 when there is none — and a PID 1 that is
  a plain `sleep infinity` never waits.
- With `prctl(PR_SET_CHILD_SUBREAPER)` set, an orphaned `sleep` shows
  `ppid == tina` in its dead command's session, and its `/proc` entry
  vanishes the moment it exits: the VM's own SIGCHLD handling reaps it.
- **Why there is no reaper thread**: a second thread that reaps a child
  the VM owns ABORTS the process — `process_linux.cc:229: Wait for
  process exit failed: ECHILD` is an assert (reproduced: core dump). A
  `waitpid(-1, WNOHANG)` tick, the brief's first option, would race the
  VM for every running command and lose the process when it won. So the
  brief's "WNOHANG tick or SIGCHLD reaper" is exactly what must not be
  built in the tina process.

The fix is one call: `orphan_reaper.dart` (new) `becomeChildSubreaper()`
(`:47`, Linux only; `PR_GET_CHILD_SUBREAPER` writes through prctl's
second argument, which the test reads back), called from `bin/tina.dart`
after the launcher init (`:10`). macOS reaps orphans in launchd.
Known exception, in the module and README: a descendant that called
`setsid` itself is a leader of its own session and goes to PID 1 at
tina's exit, as before — the same limitation `killProcessTree` records.
No pkill, no killall. Tests `orphan_reaper_test` (2, real processes
through the trampoline): the attribute is set and readable; an orphan is
re-parented here, keeps its command's session, and is reaped when it
dies — no zombie under tina.

The image-side half stands (triage 9a): a real init as PID 1 is still
the complete fix for everything tina does not own.

## 11 — background job handles lost on resume

**Verified.** `ProcessJobs` was memory-only: a detached job's handle died
with the process and `process` answered "No live job" after a resume —
so the model re-ran something that was still running.

- `process_runner.dart:211`: `onStarted` carries the pid (the one moment
  it is known).
- `process_jobs.dart`: `JobRecord` (`:18`) — id, command line, pid,
  start time, the process's start time from `/proc` where the platform
  has it, workspace, and the log position; a job is recorded the moment
  it detaches and its exit code when it finishes. `restore` (`:179`):
  a record that was still running becomes a *restored* job; `cut`
  (`:195`) drops the records first written at or after the cut and stops
  their live jobs (as tina_subagents does for its children); `liveness`
  (`:249`) checks the pid live — alive, gone, or a different process now
  has the pid (start-time mismatch where recorded); `_describeRestored`
  (`:398`): "Job … started before the last stop (<when>, in <dir>):
  <command>. No longer attached (pid may not exist). <state> Do not
  automatically rerun the command." `status`, `wait` and `cancel` all
  answer that for a restored job; a job that had exited answers with its
  exit code. Nothing re-attaches to a pipe.
- `tools_plugin.dart:456–470` (`mountOn`): the records live in the
  session log as one `tina/tools` state snapshot (`process-jobs`,
  latest wins) written through the loop's state writer — the log stays
  the only writer; the plugin keeps no file. Restored on mount; the cut
  subscription; `close()` never awaits a restored job and still records
  the exits of jobs stopped at shutdown.

Tests `process_jobs_test` (+4): a detached job's record while running and
its kept exit, JSON round trip; no record for a job that never detached;
restore with the live pid check (reused pid, dead pid, exited code; the
answer changing once the process dies); a cut drops and stops.
`job_records_test` (new): through a real loop with the tools plugin —
the record in the log, a session resumed from that log restoring it, the
description while the process runs and after it is killed.

## Chore 1 — `engine_registry_admin_test` never ran

It was tagged `wasm-runtime`; CI's `tina_wasm` job excluded that tag and
no workflow included it. It could not have run: it imports
`engine_registry.dart`, which reaches `dart:_wasm` through the component
runtime and the WASI store, and nothing runs dart2wasm tests (the
dart-embedder workflow runs a compiled C fixture). Its pins — the admin
plugin on every session, ungated; the remote-prompt extension only when
selected; both roots mount the admin — are now
`engine_registry_wiring_test` (4), a source-level check that runs. Its
loop test was a near-duplicate of `plugin_admin_loop_tools_test`, which
CI runs. The `tina_wasm` suite now runs whole on the VM (81 here) and
CI's `--exclude-tags wasm-runtime` is removed: a future tagged test will
fail visibly rather than vanish.

## Chore 2 — Mistral JSON mode: **not verified — no key**

`tool/mistral_json_mode_check.py` sends one request with
`response_format: json_object` to `api.mistral.ai/v1/chat/completions`
(`--schema` probes the judge's decision shape under `json_schema,
strict: true`, the promotion tin-m5ch left open) and prints the status,
whether the answer is a JSON object (and schema-valid), the answer and
the finish reason. The key is read from `MISTRAL_API_KEY` at runtime and
goes nowhere else — not to a file, not to argv, not to the output; no
header is ever printed.

Run here: **no `MISTRAL_API_KEY` in the sandbox or the host environment**
(variable *names* checked in both, values never read); the script said
so and exited 2; nothing was sent. The capability stays **unverified**
and the host is not promoted. Whoever has the key runs the two lines in
the script's header and records the result here; the second run decides
`_verifiedJsonSchemaHosts`.

## Verified locally

| Suite | Result |
| --- | --- |
| `tina_tools` | **348 passed / 13 skipped** (pipefail 16, binary_kind 6, process_jobs +4, job_records 1 new; process/reader/approval suites unchanged) |
| `tina_shell` | 7 (the `onStarted` signature) |
| `tina_wasm` | **81**, `dart test` with no tag exclusion; analyzes clean |
| `apps/tina_cli` | `orphan_reaper_test` 2, `process_launcher_test` 3; the full suite — see the ticket's final line below |
| `tool/repository` | policy untouched; the architecture check is unaffected (no new package) |

Full `tina_cli` suite on the final tree: **649 passed / 5 skipped / 1
failed** — `restart_terminal_test` "default backend, ANSI fallback…", the
TUI-needs-a-terminal failure an untouched checkout shows on this box; every
process and headless suite green with the subreaper call and the
`onStarted(int pid)` signature in place.

## CI must confirm

- `tina_tools`: `pipefail_test`'s live group needs `/bin/bash` (ubuntu
  has it); the SIGPIPE-without-trampoline case is pinned as a plain
  failure there — the runner under `dart test` has no trampoline.
- `apps/tina_cli`: the full suite with the subreaper call in
  `bin/tina.dart`; `orphan_reaper_test` on the runner's kernel (prctl
  allowed under the runner's seccomp — it is a plain prctl).
- `tina_wasm` with the tag exclusion removed (81 expected) and the
  dart2wasm build still compiling with `onStarted(int pid)` and the
  records (the portable tools plugin does not use `ProcessJobs`).
- **Live, on Nick's harness**: (a) a pipeline with a failing early stage
  now reports it (`false | true` → 1) and `… | head` results carry the
  note, not an error block — and the model stops adding its caveat; (b)
  a headless run that leaves orphans (an Xvfb, a hook compiler) shows
  them under tina and gone once they exit — `ps -o ppid,state` — instead
  of a growing `Z` count under PID 1; (c) a background job after a
  restart: `process` says "started before the last stop … still running"
  with the pid, and after `kill <pid>` "no longer running".
- **Mistral**: `MISTRAL_API_KEY=… python3 tool/mistral_json_mode_check.py`
  then `--schema`; record both outcomes here and in tin-m5ch.

## Follow-ups (not in these commits)

- **The wasm engine never boots in CI**: no job compiles and starts
  `bin/engine.dart`/`bin/tui.dart`, so the registry composition is
  validated only by a local `tool/build_wasm_runner.sh`. A boot smoke
  (the way `smoke_engine2.py` drives the native CLI) would close the gap
  the dead admin test was hiding.
- The triage's 8b: routing images to a vision model (a second provider
  leg), and the wasm leg's `ImageBlock` check.
- Job records: a per-job output tail on disk (the event file from
  tin-hobs is the right home), and the status file listing restored jobs.
- `prctl` under a seccomp policy that refuses it: the orphans go to PID 1
  as before, silently — a one-line `terminal` notice at launch when
  `becomeChildSubreaper()` returns false on Linux would make that
  visible.
