# Tina CLI

The executable application, including session composition, configuration,
plugin wiring, headless execution and terminal session ownership.

From `apps/tina_cli`:

```sh
dart pub get
dart run bin/tina.dart --config ~/.tina/config --cwd /path/to/project
```

The global configuration is `~/.tina/config`, overridable with `--config`.
It uses TOML; see [the configuration reference](../../docs/engine2-config.md) for supported settings:

```toml
version = 1
[default]
model = "your-model"

[plugins]
approval_channel = "tina/approvals-tui" # default
enabled = [
  "tina/persistence",
  "tina/plans",
  "tina/goals",
  "tina/auto-compact",
  "tina/subagents",
  "tina/update",
]
```

A bare model uses the Anthropic wire with `TINA_LLM_ENDPOINT` and
`TINA_LLM_TOKEN` (or Anthropic credential environment variables).
Built-in provider descriptors can also be selected with `provider`.
Legacy `[providers.<id>]` tables now support `name`, `wire`, `base_url`,
`api_key`, `auth_token`, `models` and `disabled_models`. A new provider defaults
to the OpenAI-compatible wire and requires a base URL. Setting `wire` on a
built-in also requires a base URL. Supported wires are `anthropic`, `openai`
and `gemini`. For example:

```toml
[default]
provider = "local"
model = "vendor/model"

[providers.local]
wire = "openai"
base_url = "http://localhost:8080/v1"
models = ["vendor/model|My model"]
# api_key = "..."  # alternatively set LOCAL_API_KEY
```

Configured credentials and endpoints override environment values. Environment
fallback uses the provider's built-in key variable or `<PROVIDER_ID>_API_KEY`,
`<PROVIDER_ID>_AUTH_TOKEN` and `<PROVIDER_ID>_BASE_URL` (uppercase, hyphens become
underscores). Anthropic `api_key` uses `x-api-key`; `auth_token` uses bearer auth.
Model labels after `|` are display-only. Disabled models are omitted from the
settings picker; explicit model IDs remain usable.
The default model label `scripted` still uses the real provider factory;
it is not an offline demo provider.

The list above is the default when `[plugins].enabled` is absent. An explicit
list with `selection_version = 2` replaces the full selection. Older configs
retain their formerly implicit base plugins for compatibility. Requirements are
derived from capabilities: the application needs a model provider, and enabled
consumers need their declared providers. Add `tina/file-resources` to load workspace `.tina/skills`.
Unknown, duplicate or unqualified plugin IDs fail at startup. Malformed or
unsupported configuration fails before a session is created.

Plugin scope is resolved per ID: session overrides workspace, workspace overrides
global, and global overrides built-in defaults. Workspace overrides live in
`<working-directory>/.tina/config`; only plugin overrides and the approval channel
are read from that file. They do not replace provider/model settings. For example:

```toml
# <workspace>/.tina/config
[plugins.overrides]
"tina/goals" = false
"tina/file-resources" = true
```

The same `[plugins.overrides]` table is accepted globally, above the existing
`[plugins].enabled` baseline. Missing entries inherit. Workspace `enabled` lists
are rejected so workspaces never need to copy the global list. `--config` replaces
the global config path; workspace overrides still apply. When both paths identify
the same file it is read once as the explicit global file, and Workspace-scope
writes are refused to avoid silently treating one file as two scopes.

Settings → **Plugins** shows four columns: **Session**, **Workspace**, **Global**,
and **All**. Left/right or Tab selects a column; Space/Enter toggles the plugin.
The first three columns show explicit values: `[x]` enabled, `[ ]` disabled,
`[-]` inherited. All shows `[~]` for mixed values and toggles all three scopes
together (mixed values become enabled). Ctrl-R restores inheritance in the
selected column, or all three scopes when All is selected. Descriptions remain
visible below the list; `?` opens the full text. Status shows the selected source,
active state and pending changes. Narrow terminals abbreviate column headers.

Changes save immediately. Session changes affect the current conversation;
Global and Workspace persist in their config files and apply where live changes
are supported. All validates every affected scope before saving and rolls back
completed file writes if a subsequent save fails. Unrelated settings are
preserved. When Global and Workspace point at the same file, All is refused;
choose a single scope. Other running processes are not automatically
reconfigured. Session overrides Workspace, which overrides Global.

Plans, goals, auto-compaction and file resources support live enable/disable.
Changes requested during a turn wait until it finishes. Unload removes commands,
executors, hooks, subscriptions and frontend contributions; reloading creates a
fresh instance and lets the plugin replay its state from the transcript. Failed
activation cleans partial registrations and leaves existing plugins loaded.
Persistence, subagents and agent-managed context require restart; their configured and loaded states
can therefore differ. The system-instruction plugin is optional. Settings show
which enabled consumer or application capability requires each provider.
Dependency validation rejects removing a provider while its consumers remain enabled. Channel changes use the approval-channel
setting and require restart.

Required plugins can still be enabled in missing scopes, including through All;
the dependency requirement does not imply that every scope has a saved override.
Columns show the actual saved values, and masked scope changes refresh metadata
even when the current conversation's effective configuration stays the same.

Experimental agent-managed context is disabled by default. Enable `tina/dynamic-context`
in Settings → Plugins, or add this to the workspace `.tina/config`, then restart:

```toml
[plugins.overrides]
"tina/dynamic-context" = true
```

Each primary conversation gets a separate temporary `live.json` identified in
the model's instructions. The agent can edit it with existing file tools; only
that exact file receives an automatic write grant. Changes are validated before
the next model request. The original log stays intact, and persistence saves
accepted edits for resume. Automatic compaction and `/compact` pause while the
plugin is loaded. The setting applies to interactive and headless sessions;
child agents retain their existing context policy. See the
[context plugin](../../packages/plugins/tina_dynamic_context/README.md) for the format and recovery rules.

For a read-only visualizer, also enable `tina/dynamic-context-tui` and open `/context`.
It shows accepted messages, estimated tokens, pending file status and the latest
accepted replacement. `T` switches messages/changes, arrows scroll and Esc closes.
The viewer can be toggled live once `tina/dynamic-context` is loaded; it never applies edits.

Plugin authors opt into live changes with `PluginDefinition(live: true)` (or
`registry.register(..., description: "...", live: true)`). Every definition
requires a nonempty `description`, available even while the plugin is disabled. `closeSession` must terminate their resource
and background-work lifecycle. Registrations made synchronously during `mountOn`
are automatically owned by the plugin; subscriptions created later must be
released by its lifecycle. The loader defaults unfamiliar plugins to restart-only.
The Plugins settings submenu selects already registered factories; it does not install or download
Dart packages.

IDs use `publisher/name`; `tina/` is reserved for first-party factories.
Embedding applications can register other publishers through the assembly's
`registerPlugins` callback. Config selects registered factories and does not
download code or import arbitrary packages.

`/settings` edits the global default provider/model, provider tables and enabled
global plugin list and approval channel. Replacing the global list clears global
per-ID overrides; workspace and session overrides remain independent. Credentials are masked. Save validates the draft, preserves
unrelated legacy tables, detects external edits and atomically replaces the
file with owner-only permissions on POSIX. TOML formatting/comments are
normalized on save. Escape discards the draft. Saved providers and models appear
immediately in `/model`, its completion and the model picker in every open panel.
Endpoint, credential and generation changes apply to the next provider request,
including subagent requests; an existing stream
finishes with its original settings. Model selection and token spend are
preserved. Default provider/model changes remain preferences for future launches.

The default model selector and `/model` share the original searchable picker:
one search field, models grouped under provider headings, and arrows that skip
the headings. Choosing a default model selects its provider too. `Providers and
models` opens the expandable checkbox tree: Right expands, Left collapses,
Space enables providers/models, and credentials and endpoints can be edited
inline. Enter applies the tree draft; Save changes writes the global config.
Escape cancels that draft. Advanced provider fields remain available under
each provider's Advanced settings row.

Provider pooling is rejected explicitly. Legacy rate limits, quotas, theme and
reasoning settings are preserved on save but are not implemented by this editor
or wired by the new assembly. Workflow configuration stays deferred.

With defaults, `/plan`, `/goal`, `/mode`, `/settings` and `/quit` are registered.
`/` completion reads that command registry; `@` completion reads workspace
paths. The selected approval channel handles permission requests. The default
`tina/approvals-tui` supplies the console dialog. `tina/approvals` tracks pending
requests and `tina/tools` enforces decisions; application code mounts generic
console contributions and does not wire sandbox callbacks.

The file picker searches and scrolls through the full tracked/untracked listing,
including initialized submodules. Git ignore rules apply; outside git, generated
and dependency folders are skipped. Enumeration has no file-count or depth cap.
Bare `@` spreads the initial results across source folders; Up/Down scroll through
all results. Unicode and whitespace paths use Git's NUL-delimited output. A
three-second snapshot cache refreshes moved/added files and shares scans between
concurrent keystrokes.

`[plugins].approval_channel` selects exactly one registered channel provider,
independently of optional feature plugins. `enabled = []` still has approval
handling. Missing, duplicate and cyclic capability dependencies fail before
plugin factories run. No attached frontend or transport means denial.

The built-in `tina/approvals-stream` exposes requests to an embedding transport;
it does not send SMS or open a network listener. A transport subscribes to its
`requests` stream and calls `respond(request.id, decision)` after authenticating
the responder. A third-party channel plugin can provide the same capability.
Requests expire after five minutes by default, are cancelled with their turn or
session, and reject late or duplicate replies. They are not persisted across
restarts. See [approval plugin](../../packages/plugins/tina_approvals/README.md) for the
registration and transport contracts.

Dialogs fit the available screen space and keep the selected choice visible.
Tab opens full request details; arrows scroll, Tab or Enter returns to choices,
and Escape denies. Resizing preserves the current choice and details view.
Replies stream into the conversation as text arrives. Escape cancels the active
turn; another turn can then be submitted. Resizing reflows the conversation and
preserves the current input draft. Interrupted reply text remains in the log.
The workflow plugin is preserved separately in `tina_workflows`, still backed
by Attractor. The new app depends on neither package and does not mount it.

## Sessions

`tina/persistence` owns session storage and defaults to
`<working-directory>/.tina/sessions.db`. The application assembly supplies its
store opener; the host has no filesystem or SQLite dependency. Override the
location with `--store FILE`. List or resume using the default location:

```sh
dart run bin/tina.dart --cwd /path/to/project --resume
dart run bin/tina.dart --cwd /path/to/project --continue
dart run bin/tina.dart --cwd /path/to/project --resume SESSION_ID
```

Use `--import-sessions PATH` to convert legacy files into the new store;
`--dry-run` previews without writing. The source files remain unchanged.
`--store`, resuming and continuing require persistence to be enabled.
Bare `--resume` opens a session picker before loading the app. Up/Down selects,
Enter resumes, and Escape cancels. Each row shows its last saved date/time in
local time and a short title or preview of its first user input. Piped input
retains the numbered picker (Enter/q cancels). `--continue` (or `-c`) resumes
the last updated main session.

## Verification

From `apps/tina_cli`:

```sh
dart analyze
dart test -j 4
```

From `apps/tina_cli`:

```sh
dart test --tags tty --run-skipped test/app_smoke_test.dart
```

The PTY test starts the actual entry point with isolated config and a localhost
Anthropic response stub. It checks startup, mode display, command suggestions,
partial output before model completion, resize during streaming, cancellation
of a stalled request followed by another turn, compact approval denial and
remembered approval, settings open/resize/close, listing/resume, terminal
restoration and process exit with stdin still open. It starts at 80×10, 80×24
and 120×30 and resizes through 100×20, 40×8 and 80×10. Its provider endpoint and
API key come from a temporary custom provider table. It needs Python 3, a POSIX PTY and local
socket access, but no API credentials or external model service.

It can also be run from the repository root:

```sh
python3 tool/smoke_engine2.py --dart /path/to/dart
```

Use the same Dart SDK as the package's build hooks. This checks terminal byte
I/O and lifecycle; human visual acceptance and the remaining interaction
features still need work. Session commands are deliberately deferred.


The CLI supports `--configure`, `--version`, and `--completion bash|zsh|fish`.
Startup flags, help and shell completions use one declaration schema. Plugins
contribute feature flags through `PluginDefinition.cli` (`PluginCli` in
`tina_host`); the application keeps configuration, workspace, store, resume,
import and terminal startup options. Declarations are available before plugins
are constructed, so `--help` and completions need no configuration or provider.
Duplicate names and short aliases are rejected across the whole catalog.

`PluginCli.sessionCommand` can select a headless handler from the parsed options.
The CLI prepares its input, starts a session, resolves the enabled owner by ID
and invokes the handler with session operations and output callbacks. It handles
signals and shutdown. A disabled command owner produces an error; using its flag
does not enable it. Embedders register extensions with `runCli(registerPlugins:)`;
the same definitions are used for parsing and session construction.

Inside a session, arguments are completed by plugin-owned `Command.complete` callbacks.
Settings menus filter as you type; Tab completes supported text fields.

## Conversation controls and headless runs

`tina/session-controls` is enabled by default and supplies `/model` (a searchable
picker), `/model provider/model`, and `/clear`. Explicit plugin selections can
enable it through Settings → Plugins. Model switching retains history and
changes only the active conversation. Its selection is saved by persistence;
resume restores it unless `--model` overrides it. Older sessions without model
metadata fall back to the configured default. `/clear` resets the display and
request context through an append-only log event; budgets, mode and plugin state
remain intact. The compaction plugin supplies `/compact`, preserving recent
turns and storing its summary.

Submitting a message while the agent is busy steers the active conversation.
The loop closes an unfinished model response, preserves its text, pairs pending
tool calls, and runs the new message through the normal input hooks before the
next request. Process tools yield a job ID and partial output without killing
the command. The tools plugin's `process` tool can inspect, wait for or cancel
that job; waits also yield to new input. Other tools finish their current atomic
operation before the new message is handled. Slash commands remain queued until
the conversation is idle.

Resume restores submitted messages into Up/Down editor recall, including those
before compaction or `/clear`. Each panel keeps its own history and draft.

`--model provider/model` selects a model at startup; `--models [provider]` lists
models. `--goal "objective"` runs headlessly until the goals plugin judges it
achieved; `--goal -` reads the objective from stdin and `--goal @FILE` from a
file (a harness need not hold a pipe open; a relative `@FILE` resolves against
the process's working directory, not `--cwd`). A goal that itself starts with
`@` is written with the `@` doubled: `--goal "@@alice's PR: fix the flaky
test"` runs the goal `@alice's PR: fix the flaky test`. The goal is also the
first instruction. These can use `--continue` or `--resume ID`. The exit code
names
how the run ended: 0 achieved, 70 not verified or turn bound reached, 75 nothing
judged (judge or provider unavailable; retry), 69 a turn failed, 65 invalid
input at the operation boundary, 130 cancelled; a usage error is 64.

`--max-goal-turns N` sets an explicit positive turn bound. Without that bound the
plugin continues while judgments report more work is needed; uncertain/failed
judgments stop the run. `tina/goals` must be enabled. Goals accept 1–500 characters
after trimming whitespace, wherever they are read from. A goal that fails that
check is reported as one line on stderr — and on stdout for a headless run —
with a pointer to `--help` rather than the whole help text.

A headless command run also writes its end to `<store>.status` (by default
`<cwd>/.tina/sessions.db.status`), atomically, as it exits: `session`,
`exit_code`, `state`, `stop_reason`, `reason`, `detail`, `turns` and `at`. The
next run removes the previous status before it starts, so a harness can wait
for the file instead of polling the process. `--on-exit COMMAND` runs
`COMMAND` through `/bin/sh` at the same moment with `TINA_EXIT_CODE`,
`TINA_SESSION`, `TINA_REASON` and `TINA_STATUS` (the status file's path) in its
environment; tina waits at most 5 s for it and sends its output to stderr as it
arrives, and its last lines are read to the end of the pipe after it exits.
A hook still running then is left to finish on its own and does not delay the
exit: the process exits explicitly rather than waiting for the event loop. The
hook runs for every submitted run, including one that dies on an error — the
status then reads `internal-error` with exit code 66. A usage error (64) starts
no run: no status is written, no hook runs, and the previous status is left as
it was.

That freedom has one condition. Once tina stops reading — at the limit, or at
its own exit — the hook's stdout and stderr have no reader, and the hook's next
write raises SIGPIPE, which kills a process by default. "Left to finish on its
own" holds for a hook that has stopped printing; a hook that keeps running and
printing past that point should redirect its output and detach:
`--on-exit 'cmd >/dev/null 2>&1 &'`. What a hook prints before tina stops
reading is on tina's stderr.

Session notices — how the app tells the user something — are printed to stderr,
prefixed `tina:`, as they arrive during a headless command run. The one that
matters most: when no OS sandbox backend is available (bwrap or sandbox-exec
missing), the first command runs unconfined (or is refused, per the setting) and
the one-time warning, `OS sandbox unavailable (<reason>): commands run
unsandboxed`, is such a notice — once per run, not per command. The model's
prompt carries only a short standing clause (`OS sandbox: unavailable; approved
commands run unconfined`), so it does not echo the paragraph in every result;
the reason lives in the warning, for you.

Each turn's final reply goes to stdout and failures go to stderr. Achieved goals
return zero; incomplete goals and provider failures return nonzero. Ctrl-C
cancels the run. Headless approval requests are denied rather than waiting for
input or widening permissions.
