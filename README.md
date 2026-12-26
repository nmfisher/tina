# Tina

Tina is a terminal coding agent. The `tina` executable in `apps/tina_cli` runs engine2:
one agent loop, with tools, persistence, plans, goals, compaction, subagents,
provider policy and updates supplied by plugins.

## Install and run

```sh
curl -fsSL https://raw.githubusercontent.com/nmfisher/tina/main/install.sh | sh
tina --configure
tina --cwd /path/to/project
```

```sh
# wasm variant — the whole agent in one sandboxed binary:
curl -fsSL https://raw.githubusercontent.com/nmfisher/tina/main/install.sh | sh -s -- --wasm
tina-wasm-host --cwd /path/to/project
```

The installer downloads the latest **published** release; a checkout's cutover
changes become available there only after a release is published. It verifies
the release manifest with minisign (install `minisign`, or explicitly choose
`--insecure-checksum-only`). Supported bundles: macOS arm64, Linux x64 and arm64.
The private bundle is `${XDG_DATA_HOME:-~/.local/share}/tina`, with a launcher
symlink at `~/.local/bin/tina`. `--dir` and `--bundle-dir` override these locations.

`--wasm` installs the wasm runner instead: the whole agent — engine, TUI,
plugins — compiled to WebAssembly inside a single sandboxed host binary, with
no native code on your machine. It ships for macOS arm64 and Linux x64,
installs to `${XDG_DATA_HOME:-~/.local/share}/tina-wasm-host` with a
`tina-wasm-host` launcher (the native install above is untouched, and either
variant can be reinstalled without disturbing the other), and reads the same
`~/.tina` config — the first-launch settings guidance below applies to it too.

Plugins are compiled to WebAssembly with the Dart-to-wasm compiler, which the
wasm runner ships WITHOUT (zero compiler bytes by default). The first
`plugin_build` asks before downloading it (~14 MB, verified against the
digest built into the runner), `tina compiler install` fetches it up front,
and `sh install.sh --wasm --with-compiler` installs it beside the runner
(under the signed release manifest, like the runner itself) so nothing is
downloaded later.

The Wasm runner reads a private config snapshot and starts in approval mode.
Provider tokens reach the guest through a restricted environment. `tina
--engine wasm` uses a JSONL session log at `.tina/sessions.jsonl` by default.
An external `--store` grants access to that file alone and requires a
filesystem that supports hard links. Workspace writes follow the approval
mode. The Wasm settings panel edits an in-memory snapshot. Use the native
settings editor for durable configuration changes.

The first launch without config opens settings. Choose a provider and model,
supply credentials in settings or the provider's environment variable, then
close settings and launch Tina. Setup starts on **Default model** in Global scope.

Type `/settings limits` to open a category or `/settings thinking` to search.
Press Tab at the prompt for suggestions. Inside `/settings`, type to search
settings, plugins, providers and models. Use ←/→ to switch categories and
↑/↓ or the wheel to move between rows. Enter edits a value. Space toggles a
switch. Escape backs out of an editor or clears a search.

Tab cycles through the scopes supported by the selected setting. On wide
screens the side pane shows the active value and where it comes from.
Press `?` for details or open `/settings modified` to review explicit
overrides by scope. Ctrl-R removes just the selected override.

## Configuration and plugins

Global config is TOML at `~/.tina/config`; `--config FILE` overrides that path.

```toml
version = 1
[default]
provider = "anthropic"
model = "your-model-id"
max_tokens = 8192

[plugins]
approval_channel = "tina/approvals-tui"
enabled = ["tina/persistence", "tina/plans", "tina/goals",
           "tina/auto-compact", "tina/subagents", "tina/update"]
```

Open `/settings` → **Plugins** to see enabled, disabled and required plugins.
Use Space to enable or disable a plugin and Enter to configure its settings.
Changes save immediately. **Plugin scopes** compares the session, workspace
and global values and lets you change all three together.

Session overrides take precedence over workspace, then global and plugin defaults.
Workspace config is `<workspace>/.tina/config`. Request limits, generation settings
and plugin preferences support all three scopes; provider credentials/catalogs and
terminal theme are Global only. Session overrides are saved by `tina/persistence`
and restored on resume. Config chooses registered plugins, not downloaded code.
Names use `publisher/name`, with `tina/` reserved for first-party plugins.

UI plugins can register settings sections and other console contributions;
see [UI contribution interfaces and lifecycle](docs/ui-contributions.md).
See [scoped settings](docs/engine2-settings.md) for the plugin API and scope rules.

In `/settings providers`, choose a provider and press Enter on **API key** or
**Auth token** to replace the credential. **Test connection** checks HTTP
reachability without sending credentials. In **Model profiles**, press C to
duplicate the selected profile. Save a provider, profile or generation draft
with Ctrl-S or F2. Escape asks before discarding unsaved changes.

**Model profiles** bundle three legs — main (conversation), subagent
(`launch_subagent` children) and approver (the permission classifier and
command-pattern suggester) — as named presets in the config's `[profiles]`
table with a top-level `profile = "name"` key. `/profile` lists them and
marks the active one; `/profile NAME` (or the picker behind a bare
`/profile`) switches, copying the profile's legs into the conversation like
a preset — `/model` still overrides the main leg per session. `--profile
NAME` launches under a profile for one run; `--models` appends the preset
listing. Configs without a `[profiles]` table keep working unchanged on a
synthesized `default` profile. See
[model profiles](docs/engine2-config.md#model-profiles).

In `/settings` → **Permissions** → **Mode and auto approval**, edit **Auto-approval classifier
instruction** to supply permission preferences. The default Session scope saves
that instruction with the conversation and prepends it to each classifier request.
In the same section, **Auto-approval classifier timeout (seconds)** defaults to
**60** and accepts positive whole seconds at Session, Workspace or Global scope.

MCP servers, including Blender Lab's official server, are supported by `tina/mcp`.
Configure them in Settings → MCP servers; see [MCP setup](docs/engine2-mcp.md).

Tina speaks the Agent Client Protocol (ACP v1 and v2) over stdio in both
roles. `tina acp` runs Tina as an agent for an editor: newline-delimited
JSON-RPC on stdin/stdout, with logs on stderr. `tina acp client [--cwd DIR] --
<command> [args...]` runs Tina's TUI as an ACP client driving another agent,
rendering its updates and answering its permission requests. Both roles
negotiate the protocol version per connection: v1 uses the classic
`agentCapabilities`/`session/load` lifecycle, while v2 uses the required
`session/list`/`session/resume` baseline, early prompt acknowledgements,
`state_update`, upsert updates, and plan/config shapes. Logs never mix with the
protocol on stdout. Client-side filesystem, terminal, elicitation, and
client-provided MCP servers are not advertised yet.

See [configuration reference](docs/engine2-config.md) for pools, rates, token
limits, reasoning/output controls, themes, credentials and completion.

Messages submitted during work show a queued confirmation and a pending count
until delivery. Reasoning appears immediately as an ongoing block with a live
estimated token count (`~`), then finishes in place. Click and drag to select
terminal text normally; no modifier or mouse-reporting toggle is needed.
Use Page Up/Down to scroll conversation history, or Option/Alt+Up/Down to
scroll one displayed line at a time. Mouse reporting is disabled by default
so the terminal handles text selection.

## Input, commands and sessions

Tina requests terminal tab attention when a response finishes or a new approval
needs an answer, on both ANSI and notcurses. Settings → Appearance → **Terminal
alerts** turns this on or off globally. The terminal's bell settings determine
the badge/icon and any sound; streamed text and ordinary repaints do not alert.

Type during a turn and press Enter to queue another input. Queued inputs run in
order; unfinished text stays in the editor. Escape cancels active work and
preserves your draft, including while a completion picker or dialog is open.
In approval dialogs, Escape stops the request; selecting Deny rejects only that
call and lets the agent continue. Ctrl+C clears the draft, or quits when it is
empty. Tools show status and live subprocess output.

`/help` lists commands from the loaded plugins. `/` completes command names;
Tab offers argument completions supplied by each plugin. `@` completes files.
Settings menus filter as you type, and Tab completes supported text fields.

With `tina/shell` enabled (the default), `!command` or `/shell command` runs
directly with your normal shell permissions, without a model request or tool
approval. Each command starts a fresh noninteractive shell in the session's
working directory. Stdout, stderr and the exit code appear in the conversation
panel through the renderer. Escape cancels the command and preserves the draft;
commands entered while the panel is busy wait in its queue.

The model's `bash` tool runs its command string under bash in pipefail
mode where bash is available (`/settings` → Plugins → **Pipeline exit
codes (pipefail)**, on by default; off, or without bash, it is `/bin/sh -c`
as before). A pipeline therefore reports its failing stage's exit code
(`false | true` is 1, not 0), and the tool's description tells the model
so. One case is a note, not a failure: a producer cut short by its
consumer — `yes | head`, `find | head`, `cmd | grep -q` — ends by SIGPIPE
while every later stage exited 0, and the result reads `exit code: 0`
with a `note:` line saying what happened. The approval economy reads the
same script either way, so saved approvals keep matching.

Read approval prompts offer an **Allow all reads in this directory** checkbox.
Selecting it and allowing the request saves read access globally by default,
or updates an existing workspace/session override. Verified reader commands
(`ls`, `grep`, `cat`, `head`, `tail`), including simple literal shell invocations,
can then read that directory without another execution approval.
The checkbox shows the directory it applies to;
it does not grant writes or approve arbitrary shell scripts. The saved list
can be edited in Tools settings. `/update` runs immediately while a
conversation is busy.

Write and edit approval prompts offer an **Allow all writes in this directory**
checkbox. Selecting it and allowing the request remembers the displayed directory
and its descendants, using the same persistence scope as read approvals. Later
file writes there run without prompting, and sandboxed commands can write there
after their execution is approved. Unchecking the box or denying the request
saves nothing. Remove a grant in Tools settings under **Writable directories**.

Conversation panels render in the workspace the app hands the TUI: each
panel keeps its own draft, input history and queued messages, and wide
terminals can show two panels side by side. Opening additional
conversation panels from inside a running TUI was removed with `/spawn`:
start a new conversation by launching tina again (or `--resume`/
`--continue` to reopen a saved one).

- `/panels` shows each panel’s visibility and whether it is idle, running or
  awaiting approval. Enter restores the selected panel.
- Ctrl+G or Ctrl+W enters panel navigation: arrows/Tab select, Enter focuses,
  Escape cancels navigation.
- Ctrl+O toggles the selected panel between full width and the split layout.
- Ctrl+X or `/close` closes the focused panel and cancels its running turn.
- With multiple conversations or hidden panels, the status bar shows their
  count. Focus it with
  Ctrl+G then Down/Tab and Enter; press Enter again to open panel controls.
  Up/Down selects, Enter restores, M minimizes, and X toggles maximization.
- `/quit` exits the whole application, cancelling work in progress.

This is supplied by the default `tina/panels-tui` UI plugin. If your config has
an explicit enabled-plugin list, add it and restart. Saved conversations can
be resumed individually; the arrangement of open panels is not persisted.
After shutdown, Tina prints a command to resume the saved main session,
including any custom config and store paths. Empty sessions have no resume hint.
In the `--resume` picker, type to search by title, summary, model, session ID
or local save time. Press Enter to resume or Escape to clear the search.
Resuming paints a recent page first. Page Up or scrolling upward loads older
pages on demand, within the terminal's retained scrollback limit. The engine
restores the full session for model context and session state.

```sh
tina --resume                       # list and select a workspace session
tina --continue                     # continue the most recently updated session (-c)
tina --resume SESSION_ID            # continue a saved session
tina --store /path/to/sessions.db    # override the SQLite store
tina --completion zsh               # bash and fish also supported
```

New sessions live in `<workspace>/.tina/sessions.db`. Old session files are left
intact; use `--import-sessions PATH` to convert them first (see the
[import guide](docs/engine2-session-import.md)). The old session
slash commands have deliberately not been ported.

Normal interactive launches use notcurses to display attachments and MCP tool-result
images inline. Images scroll with the transcript, resize with the panel and
survive session resume. Notcurses uses terminal pixel graphics when available,
with colored block graphics as its fallback. If native initialization fails,
Tina restores the terminal and uses ANSI, which shows image captions. The status
bar shows the active backend. `--backend ansi` and `--backend notcurses` select
an explicit renderer; `--backend auto` restores automatic selection.
This presentation belongs to `tina/chat-tui`; the console
backend owns graphics and the engine carries provider-neutral image content.
An image caption confirms the attachment arrived; inline graphics are available
on the notcurses backend, including when using `--resume`.

Shift-Tab cycles **ask → read-only → allow-edits → auto**; `/mode NAME` selects
one directly. The single `tina/mode` plugin owns both the permission policy and
its console attachment. Auto reviews tool operations with a safety judge and
asks you when the judge denies or cannot decide. See the
[mode plugin](packages/plugins/tina_mode/README.md) for exact behavior.

`tina --no-sandbox` disables OS filesystem and network confinement for that run,
including new panels and subagents. Mode and approval checks still apply.
The switch is not saved; add it again when resuming. Commands can also request
separate human approval to run outside the sandbox for one invocation.
See [engine2 sandbox behavior](docs/engine2-sandbox.md).

`tina --yolo` starts a session with every permission and approval check
disabled — reads, writes and commands run anywhere without asking, and the
safety judge never runs. It is a launch-time flag only (not available via
`/mode`, not persisted) and bypasses only the permission gate: OS filesystem
and network confinement still follow `--no-sandbox`. Run
`tina --yolo --no-sandbox` for a fully unconfined session. A prominent warning
is printed at launch. Meant for trusted, disposable environments.

Every command runs through a small exec trampoline that detaches it from
the conversation terminal (`setsid`); a cancelled or timed-out command is
stopped together with its descendants. On Linux tina is also a child
subreaper: a process a command left behind (a test runner's Xvfb, a build
hook's compiler, `npm run dev &`) is re-parented to tina rather than PID 1
and reaped when it exits, so a container whose PID 1 never waits — a plain
`sleep infinity` — does not collect them as zombies. A descendant that
called `setsid` itself is the known exception, as it is for the tree kill.
Nothing in tina signals processes it did not start: no pkill, no killall.

Background jobs (`bash`/`exec` with `background: true`, or a command that
yielded to new input) are recorded in the session log the moment they
detach — id, command line, pid, start time, workspace — as `tina/tools`
state. A session resumed after a stop or a crash restores the records: the
`process` tool reports "started before the last stop; no longer attached
(pid may not exist)", checks whether the pid still lives (and is still the
same process, where the platform records start times), and answers with the
exit code when the job had finished. It never re-attaches to a job's output;
stop a job that should not run yourself (`kill <pid>`). A rewind drops the
records of jobs launched after the cut and stops them.

### Context window and overflow

Every model has a context window (`/settings` → Models shows it). The
`tina/auto-compact` plugin summarizes older history when a turn ends above
80% of the window, and — on by default — at the moment a request would grow
past 80% of the window, before that request is sent, so a long tool-looping
turn does not grow past the ceiling between turn ends
(`/settings` → the auto-compact plugin: **Compact before the context
overflows** turns the second trigger off; **Auto-compaction threshold** set
to 0 turns both off). Every size estimate counts the whole serialized
request — system prompt, every message with tool-call inputs and images,
the tool schemas — through the same byte-based gauge the pre-send guard
uses, so the trigger and the refusal cannot disagree. A summary request
carries at most 80% of the window in history, so a session already past
its window is brought back under it progressively — the oldest portion
that fits is summarized, `/compact` again for the rest. When a request
still cannot fit, it fails before any round-trip with the numbers and
what to do — start a new session and carry
the task over, or enable compaction — and a provider that refuses a
too-large prompt is reported the same way. "Continue" cannot recover a full
context; nothing retries it.

### Turn policy

A turn can run away — loop in tool calls for hours — and a headless
operator had nothing between watching and killing the run. The
`tina/turn-policy` plugin (on by default) nudges the turn itself: after
`model_calls_per_turn` model requests without completing (default 60,
`/settings` → Limits), one fixed notice goes out with the next request —
"wrap up, or state plainly what is blocking" — as a user-role message
after the history and the tool results, counted like any input and never
sent while a tool is in flight. **Send a second notice** (off) adds a
final one at twice the budget. A turn still running at three times the
budget is ended as a failure: the `turn_ended` entry carries the stop
attributed to the plugin (`failure: true`) and a diagnostic with the call
count, the time spent and what the notices said; the status file shows it
as `last_error`, a goal run exits `goal/turn-failed`. Nothing is
truncated — every call is in the log and the next message continues from
there. **End the turn at the budget, no notices** (off) is the aggressive
variant: failure at the budget itself. A budget of 0 turns the policy
off.

An operator's `steer:` or `stop:` at the same boundary wins: the request
that boundary was building is never sent, no notice is spent, and the
steered turn starts with a fresh budget. The same policy runs in the
TUI, under `--yolo` and headless; subagents do not inherit it. A config
with an explicit `[plugins] enabled = […]` list must name
`tina/turn-policy`.

### Asking a stronger model

The `consult` tool (`tina/consult`, on by default) lets the model ask a
stronger model one question — but only with your permission, each time, and
only with a model you named. **No consult model is configured by default**:
set **Consult model** to a backend CLI and, optionally, its model — `codex`,
`codex/gpt-5`, `antigravity` (`/settings` → Models) — until then the tool
answers "no consult model configured" and nothing is sent. Its description
is biased to over-use on purpose ("if you find yourself thinking *I think it
works like…*, stop and consult"), because a self-contained question costs
little and a wrong guess costs a turn; from the third consult in a turn
(**Note after this many consults in a turn**) the result carries a note
suggesting the model tell you directly if the answers are not converging —
information, never a block.

Alternatively, set **Consult command** (`tina/consult/command`) globally
or for this session. It overrides the model preset. For example,
`/opt/bin/advisor --model "code expert"` reads the approved prompt from
stdin and writes the answer to stdout. A standalone `%prompt%` argument
passes the prompt as one argument instead (visible in process listings).
Use `%output%` for a private answer file. Quoting groups literal arguments.
There is no shell expansion. The same isolation applies, so use a standalone
executable and keep secrets out of the visible command. Only `codex` and
`agy` receive their respective API key.

Every consult is an approval: the question and the context appear in full,
verbatim, with the model that would be asked — inline in the TUI (Tab for the
whole text, PgUp/PgDn to page) and over the pipes approval stream headless —
and nothing leaves the machine until you say Yes. There is no "always
allow", no remembered rule, and the auto-approval classifier never sits in
front of it; under `--yolo` a consult still asks, and a headless run with
nobody to answer gets a denial.

Use a trusted standalone `codex` or `agy` binary on PATH. Tina starts it
with a fresh home, an empty workspace and access to the network. The
backend receives only its own API key from the parent environment.
Set [`CODEX_API_KEY`](https://developers.openai.com/codex/noninteractive/)
for Codex or [`GEMINI_API_KEY`](https://antigravity.google/docs/install/?tab=cli)
for Antigravity. Cached logins, personal CLI settings and project files
are outside the sandbox. A missing key or unavailable sandbox
(macOS `sandbox-exec`, Linux `/usr/bin/bwrap`) stops the consult.
Tina disables shell execution and plugins in Codex and supplies
[deny rules](https://antigravity.google/docs/permissions/?tab=cli)
for commands, files, URLs and MCP in Antigravity.
The answer comes back framed as
advice: the model is told it still owns every action and to say that it
consulted. A question that leans on something only the session has ("the
file I just read", "as discussed above") is refused before any approval, with
the fix in the message: the consult model sees only what is written in the
call.

### Headless runs

`tina run "prompt"` (or `--goal "…"`) runs a session to completion with no
terminal, and `--pipes` drives one over stdin/stdout JSON (requests in,
events out). The session log is the record of what happened; everything a
harness reads is a view of it.

- **Events** (`--pipes`): `{"op":"events","afterSeq":-1,"kinds":["tool_call",
  "tool_result","turn_ended","error"]}` pages the event projection of the log
  — tool calls with an argument digest, results with outcome, elapsed time and
  exit code, model responses with token usage, turn boundaries, errors with
  their diagnostic, recoveries — and streams it live from then on. Every event
  carries its source entry's `seq`, so a page's `nextAfterSeq` resumes the
  stream after a disconnect without a gap or a repeat.
- **Status**: `<store>.status` beside the session store
  (`.tina/sessions.db.status`) is a compact view of the log, rewritten
  whenever the session changes while the run lives — phase (`idle`,
  `thinking`, `tool`, `waiting-approval`), the open turn, the model, token
  spend, the last tool with its outcome, elapsed time and exit code, the
  last error's diagnostic, and `steer_pending` when a steer is waiting —
  so a loop can tell whether the run is alive and what it last did
  without parsing the log. It is change-gated (an unchanged view is not
  rewritten) and written atomically. At exit the same file carries
  `exit_code`, `stop_reason`, `reason` and `detail` beside the last view,
  and `--on-exit <cmd>` runs with the same facts in the environment.
- **Steering**: write `<store>.steer` beside the store
  (`.tina/sessions.db.steer`), one directive per line:

      steer: Use the read-only path for the migration; skip the docs.
      stop: enough for today

  The file is read once at each boundary — before every tool call and every
  model request, and at every turn's start — and consumed. `steer:` becomes the
  next input: a tool in flight finishes, the turn yields at the boundary and
  the steer runs as its own turn (at a turn's start it is applied to that
  turn's input, logged as a rewrite by `tina/steering`). `stop:` ends the turn
  at the boundary with the reason, recorded in the log; a goal run then exits
  130. A steer written while nothing runs waits for the next boundary, and one
  written just before a crash is read by the next run's first turn. The plugin
  is on by default; a config with an explicit `[plugins] enabled = […]` list
  must name `tina/steering`.
- **Turn policy**: a turn that has run 60 model calls without completing
  gets one notice to wrap up, and at 180 it is ended — `ended by turn
  policy: the turn made 180 model calls over 3h 12m …` — in the `error`
  event, the status file's `last_error` and the exit record's `detail`;
  a goal run then exits 69 (`goal/turn-failed`). An empty turn — no
  reply, no tool — gets one explicit "act now" continuation before the
  goal verdict is read. See [Turn policy](#turn-policy).

`/update` checks for a release. `/update install` downloads, requires a matching
SHA-256 checksum, validates the archive, then requests approval through the
configured channel before replacing a marked private bundle. Restart afterward.
This is checksum verification over HTTPS; the command does not verify minisign
signatures. The installer above supports signature verification.

## Build and test

```sh
git clone --recurse-submodules https://github.com/nmfisher/tina.git
cd tina
./tool/build_bundle.sh host
python3 tool/smoke_engine2.py --binary build/cli/macos_arm64/bundle/bin/tina
python3 tool/smoke_notcurses_images.py --binary build/cli/macos_arm64/bundle/bin/tina
```

Requires Dart 3.12 or later. The build script also supports `linux-x64`,
`linux-arm64`, `macos-arm64` and `all`; Linux builds use Docker. Release CI runs
terminal smoke tests against each built target before packaging.

Input classification is supplied by `tina/classification` (see the configuration
reference). Repository classification and indexing remain deferred. Workflows/Attractor remain
available as standalone packages, disconnected from the app. The legacy
`tina_app`, `tina_engine` and root application sources have been removed. See
[package architecture](docs/ARCHITECTURE.md).

## Run from source

From the repository root:

```sh
cd apps/tina_cli
dart pub get
dart run bin/tina.dart --help
dart test
```

The application package and installed command are both named `tina`.
The repository root has no Dart package. Shared architecture and CI checks
live in `tool/repository`; reusable libraries and plugins live under `packages/`.
Each package keeps its own development tools.
Build release bundles from the repository root with `./tool/build_bundle.sh`.
