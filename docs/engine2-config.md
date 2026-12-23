# Engine2 configuration

Conversation scrolling: **Option/Alt + ↑/↓** moves one displayed line at a time
(Option on macOS); **Page Up/Down** moves a page. The mouse wheel also scrolls
line by line. Plain ↑/↓ recalls input history. Scrolling preserves the current
draft and cursor, including while a response streams. `/help` lists these keys.

Drag with the left mouse button in a conversation to select text. Hold the
pointer at or beyond the top or bottom edge to scroll and extend the selection
across pages. Release to copy to the system clipboard; the status bar confirms
the copy. Esc cancels without copying. Selection uses a snapshot of the retained
conversation rows, so streaming output cannot change the copied text. Settings and
the resume picker support clicking and scrolling through their lists. On macOS the clipboard
uses `pbcopy`; Linux needs `wl-copy` or `xclip`. Resize cancels an active drag.

The CLI application owns one configuration reader for interactive and headless runs. Global TOML lives at
`~/.tina/config` (`--config FILE` overrides it). `/settings` and `--configure`
edit it, preserving unknown legacy tables. Live `/settings` also supports Session
and Workspace scopes; Tab switches scope in menus. See [scoped settings](engine2-settings.md).
Saving is atomic, uses mode 0600,
and rejects externally changed files. Generation settings has two controls: **Output limit** (Automatic or a number)
and **Thinking** (choices for the selected model). GLM-5.3 and GLM-5.4 offer
Automatic, Low, High and Max; they cannot turn thinking off. Automatic means
the server default, which is **Max** for that family — the deepest reasoning,
and the one most prone to GLM-5.4's documented "marathon thinking"; pick High
or Low for long agentic turns. Use arrows to select,
type an output limit, Ctrl-U to restore Automatic output, and left/right to
choose thinking. **Ctrl-S or F2 saves the generation draft.** When you
open generation from a provider’s advanced settings, Enter adds the changes
to that provider draft. Save the provider to apply them together.
Automatic output uses model metadata, then the global fallback. An explicit
number takes precedence. Automatic thinking uses provider defaults; choosing
a thinking level replaces the old budget/effort combination automatically.
Existing custom thinking budgets remain visible and can be replaced using the
same control. Escape asks before discarding unsaved changes.
`/settings` can open while a model request or tool is running. Saved generation
settings apply to the next model request; the current request continues with its
original values. Theme changes apply immediately. The hardware text cursor follows
the theme's foreground color, and the terminal-profile cursor color is restored
on exit or when returning to the default theme. Default-model changes apply to
new conversations; restart-only plugin changes remain marked pending. Session
overrides are restored with their saved session.
**Plugins** in `/settings` applies supported plugin changes between turns.
The grid has Session, Workspace, Global and All columns. Left/right or Tab moves
between columns; Space/Enter toggles. All updates all three scopes together.
`[-]` means inherited, `[~]` means mixed; Ctrl-R restores inheritance in the
selected column (all three for All). Toggles save immediately. The status row
shows source, active state and pending restart. Required plugins cannot be
disabled, but can be enabled in scopes where they are missing.
Descriptions appear below the list; `?` opens the full description from
registration metadata. `--configure` also saves each confirmed change, without
starting a model session.

Legacy cached provider definitions are read offline at startup.

## Plan and approval presentation

The single `tina/plans` plugin attaches a live plan panel in the terminal: step
states, child steps, completion counts and approval state. Ctrl-P toggles visibility.
Press Ctrl-G, Tab to highlight the plan, then Enter to focus it. Up/Down select
items; Enter expands or collapses the full item text and its child steps.
Page Up/Down or the wheel scroll long details. Esc returns to the conversation
with the input draft preserved. Approval uses A, rejection uses R, and Space
toggles the selected step's progress. Browsing never submits input or approves
the plan. Small terminals collapse the unfocused panel to the active step;
focusing it opens the scrollable list. Selection and expansion survive progress
updates. Each conversation owns its plan and panel attachment.

Tool plugins provide optional action descriptions with their tool schemas;
the transcript, activity browser and approvals use those descriptions for
plain-language labels. `tina/approvals-tui` renders permissions above the input
line with the actual command, directory, affected file or colored edit preview.
Y allows the invocation once, N denies, and A opens Remember. Remember exposes
Session, Workspace and Global scopes, with directory and command-pattern controls
where offered. Arrows/Enter work; Tab opens scrollable technical details and Esc
returns or cancels. Yes/No confirmations use the same presentation and always
require a human answer.

Exact file, command and MCP grants use a common trusted approval store. Session
grants expire when the session closes; workspace/global grants survive restart
and can be revoked in Settings → Permissions. Command identities bind the
resolved executable, literal arguments, working directory where applicable,
environment and stdin. Outside directories and network remain separate
capabilities in the same review. Allow once never creates a persistent grant.
One-call approval includes the tool's atomic temporary-file/rename work,
and expires after the invocation. Request details are channel-neutral metadata;
the engine does not depend on terminal rendering.
Read-only mode freely permits workspace reads and arbitrary scripts under an
enforced read-only profile. It blocks writes before remembered grants and
requires human approval for external reads/network. Auto reviews workspace
mutations; external access still requires a human. Mode changes invalidate pending
reviews and invocation scopes and propagate to running child agents.

`tina --yolo` authorizes requested capabilities through the shared resolver for
that launch. The safety judge is skipped; explicit Yes/No confirmations still
require a human answer. The flag is excluded from `/mode` and persistence.
Protected paths and configured OS filesystem/network confinement still apply;
`--yolo --no-sandbox` also authorizes unconfined host execution.

## Activity presentation

`tina/activity-tui` is included in the default plugin set. F4 or `/activity`
opens collapsible tool results, replacement previews, errors and child progress.
Enter/Tab folds, T toggles raw arguments and call details, arrows select,
Page Up/Down or the wheel scroll, and Esc/F4
closes. F4 works during execution and preserves unfinished input.

In Settings → Plugins, uncheck `tina/activity-tui` to hide tool presentation.
Choose Session for a temporary override or Workspace/Global to persist it.
Ctrl-R removes the override. Re-enabling reconstructs recent calls/results from the transcript.
An explicit `[plugins].enabled` list replaces the default set; include
`"tina/activity-tui"` there if you want this presentation.

## Providers and pools

```toml
version = 1
[default]
provider = "pool"
model = "fallback-model"
max_tokens = 8192
# reasoning_effort = "high" # opt in only for models that support it

[providers.pool]
members = ["local/org/model", "other/fallback-model"]

[providers.local]
wire = "openai" # anthropic | openai | gemini
base_url = "http://127.0.0.1:8000"
models = ["org/model|Local model"]
context_windows = { "org/model" = 65536 } # tokens per model
# api_key = "..."          # or the provider's environment variable
# auth_token = "..."       # bearer auth on Anthropic wire
requests_per_minute = 30
min_request_interval_ms = 500
max_output = 4096
# output_token_field = "max_completion_tokens" # OpenAI-compatible wire
# structured_output = "json_object" # json_object | json_schema (OpenAI-compatible wire)
# web_search = true # OpenAI-compatible wire: server-side search while generating
# reasoning_passback = true # OpenAI-compatible wire: send prior assistant reasoning back as reasoning_content (GLM Preserved Thinking)
# stall_timeout = 300 # seconds of stream silence before a stall; default 300

[providers.other]
wire = "openai"
base_url = "http://127.0.0.1:8001"
models = ["fallback-model"]
disabled_models = ["retired-model"]
```

Built-in provider descriptors supply endpoints, credential-variable names and
model catalogs; custom tables can override them. Config credentials precede
environment values. A bare model reference defaults to the Anthropic wire.
In Settings → Providers and models, select a model and press Enter to edit
its context window in tokens. Clear the value to inherit the catalog limit
or the 256,000-token default for custom models. Save with Ctrl-S or F2.
The `context_windows` table maps model IDs to positive token counts and
overrides the descriptor's context limit for each model.
On the OpenAI-compatible wire, structured output defaults to `json_object`
everywhere; strict `json_schema` is used only for hosts verified to support
it (currently `api.openai.com`). Set `structured_output` to pin the mode for
a provider, overriding both the default and the built-in descriptor.
Environment compatibility includes `TINA_LLM_ENDPOINT`/`TINA_LLM_TOKEN` for the
bare Anthropic path, and provider-specific `*_BASE_URL`, `*_AUTH_TOKEN` and
`*_API_KEY` variables. Secrets are masked in the settings UI.

`web_search` enables server-side search on the OpenAI-compatible wire.
GLM via z.ai enables it by default and streams search notices. On the official
DeepSeek endpoint, set `web_search = true` to enable native search on Flash
in thinking mode. A custom gateway can opt in if it accepts the legacy
`web_search` declaration. Tina's spend ledger tracks reported token usage.

`reasoning_passback` (OpenAI-compatible wire) sends each prior assistant
turn's reasoning back on its message as `reasoning_content`. Tina enables it
for GLM Preserved Thinking and for thinking requests with tools on the official
DeepSeek endpoint. A custom gateway can opt in with `reasoning_passback = true`.
An explicit `false` overrides the default. Only complete blocks travel —
a thought the stream cut off mid-block stays local transcript data.

Tina records DeepSeek cache hits and uncached input separately. Plan, goal,
task, and channel updates extend the session history. Compaction on a fixed
official DeepSeek Chat Completions route can reuse the preceding prompt and
client tool schemas when server-side search is off. To run the live comparison, run
`dart run tool/perf/deepseek_cache.dart` from `apps/tina_cli`. Add `--messages`
to probe deferred tool loading on the official Messages API. Both commands
send synthetic fixtures using the configured official DeepSeek credential.

To opt into deferred MCP loading, select `deepseek-messages/deepseek-flash`
or put the following in your config. The route uses `DEEPSEEK_API_KEY` or a
credential set in `[providers.deepseek-messages]`.

```toml
[default]
provider = "deepseek-messages"
model = "deepseek-flash"
```

On this route, Tina exposes `find_mcp_tools` with a configured MCP catalog.
The model loads matching schemas on demand and tool execution still uses the
session's MCP approval rules. The session journal preserves tool loads on
resume and through compaction. Rewinding past a load removes it from the
active history. The route applies deferred loading on the official DeepSeek
Messages endpoint with Flash and a single provider target.

`stall_timeout` (seconds, default 300) is the streaming watchdog: how
long a response stream may fall silent before it is declared stalled.
The default is deliberately long — providers that do not stream
reasoning tokens (zai/glm) can think silently for minutes, and a long
think looks identical to a dead connection at shorter timeouts. A
stall no longer kills the turn: if deltas already reached the
transcript, the partial output stands and one continuation attempt
resumes from where the response left off (a notice says so); an
unpublished stall retries as any transient failure does. Bad values
fall back to the default rather than rejecting the config.

A pool member is `provider` (uses the selected model) or `provider/model`.
Models may contain slashes. Pools cannot contain pools. Routing rotates the
starting member; a transient failure can try the remaining members once,
but never after answer text or a tool call has been published. A response that
produced only reasoning can recover once, including with a single provider.
An output-limit recovery asks for brief reasoning without changing the configured
token limit. Both attempts count toward spend limits; cancellation stops recovery.
Permanent/authentication failures stop.
Settings on each concrete member control its requests; a pool is routing only.

Request slots and start spacing are shared by provider ID across foreground
and child sessions. Provider RPM and minimum interval both apply, using the
larger interval. 429/503 Retry-After adds a cooldown capped at 60 seconds.
Cancellation removes queued requests and releases active slots. There is no
unbounded retry ladder and no cross-process scheduler.

## Model profiles

A profile bundles three model legs, each a `provider` + `model` pair:
**main** (the conversation), **subagent** (what `launch_subagent` children
use) and **approver** (the permission classifier and the command-pattern
suggester). The top-level `profile` key picks the active one; `--profile
NAME` overrides it for one launch.

```toml
profile = "work"

[profiles.work]
main = "local/org/model"
subagent = { provider = "other", model = "fallback-model" }
approver = "local/cheap-model"   # a bare model inherits the session provider

[profiles.budget]
main = "local/cheap-model"
```

A one-line profile (`budget = "local/cheap-model"` under `[profiles]`) is
its main leg. Omitted legs are **not** inherited from main: an unset
subagent leg keeps the long-standing behavior (children inherit the
parent's current model at spawn), an unset approver leg falls back through
the conversation's model. A leg without
a provider inherits the session's provider. `judge` is accepted as the
deprecated spelling of `approver`.

Profiles are presets: switching with `/profile NAME` (or the profile picker
behind `/profile`) copies the profile's legs into the conversation's
current values — the subagent and approver legs as session settings, the
main leg re-pointing future requests exactly like `/model`. A profile that
omits the main leg keeps the conversation's model. A switch survives
resume. `/profile` with no argument lists the presets and marks the active
one; `--models` appends the same listing for scripts.

A config without a `[profiles]` table synthesizes a `default` profile from
the `[default] provider`/`model` lines — legacy configs behave identically
and nothing nags. Per-leg validation runs at load; failures name the
profile and the leg. Settings → Models → **Model profiles**
edits the table and the active profile. Use ↑/↓ to pick a profile and ←/→
to choose a field. Enter edits the field, C duplicates the profile and S
selects it as active. Tab switches between the table and details on wide
screens. Narrow screens show details directly. A `!` flags a model that is
unlisted or disabled. Save with Ctrl-S or F2. The main, subagent and approver
rows under **Conversation** edit individual overrides.

## Web search

Two independent mechanisms, both named web search:

**Provider-side search** (`[providers.<id>] web_search = true`) has the
provider search while it generates. Nothing is mounted; the model never sees
a client tool call, and the answer arrives with sources consulted. GLM enables
search by default. The official DeepSeek endpoint offers opt-in Flash search
in thinking mode. Tina's spend ledger tracks reported token usage.

**The `web_search` tool** (`tina/web-search`, disabled by default) is a
tool the model calls deliberately: a query in, titles/URLs/summaries out.
Enable it through Settings → Plugins or:

```toml
[plugins.overrides]
"tina/web-search" = true
```

The shipped backend is the Brave Search API and reads `BRAVE_SEARCH_API_KEY`
from the environment; result count is the plugin's "Web search results per
call" setting (1–20, default 5). Every search goes through the session's
approval flow as network access to `api.search.brave.com`, so ordinary modes
ask, and Remember… can save the grant. A setup can use one mechanism, the
other, or both — they never interact: the flag is wire-level, the tool is a
function tool.

## Agent-managed context

Experimental `tina/dynamic-context` is disabled by default. Enable it through Settings
→ Plugins, or add an override to global config or `<workspace>/.tina/config`:

```toml
[plugins.overrides]
"tina/dynamic-context" = true
```

Restart to apply the change. Each primary conversation gets a separate editable
`live.json` in temporary sandbox space. Its path and editing instructions are
provided to the model. Dedicated file tools receive a session grant for that
exact file; other files and the protected `.tina` tree keep their existing
permission rules. Shell commands keep their normal approval policy.

The plugin validates edits before subsequent model calls and persists accepted
replacements alongside the original conversation log. Automatic compaction and
`/compact` pause while it is loaded; a pending restart change does not switch
the running context policy. Persistence must be enabled for edits to survive
process exit. Child agents retain their existing plugin set. The default budget
is 32,000 tokens with 2,048 reserved for the response. The agent sees estimated
request usage and receives reminders at 25%, 50% and 75% of the total budget.
These are guidance, not a hard request limit. See the
[context package](../packages/plugins/tina_dynamic_context/README.md).

Also set `"tina/dynamic-context-tui" = true` under `[plugins.overrides]` for the optional
`/context` visualizer. It requires `tina/dynamic-context`; once that plugin is loaded,
the viewer can be toggled live. Context shows collapsible messages and tool
exchanges; Changes shows removals/additions; Details shows file and revision
information. Tab or T switches views, ↑↓ selects, Space/Enter expands, and
PgUp/PgDn scrolls. The header shows approximate request usage against the input
budget and pending file status. The viewer never applies edits.

## Limits

```toml
[limits]
max_global_tokens = 0
max_session_tokens = 0
max_turn_tokens = 0
max_request_tokens = 0
max_sub_agent_tokens = 0
max_sub_agent_depth = 3
max_sub_agent_concurrency = 3
requests_per_minute = 0
min_request_interval_ms = 0
max_concurrent_requests = 4
rate_limit_retries = 5
server_error_retries = 2
empty_response_retries = 2
```

Token/rate caps default to unlimited (`0`). Depth/concurrency for subagents
use literal counts, so `0` prevents spawning. Request concurrency `0` is
unlimited; otherwise it caps each provider's concurrent requests. The global
RPM limit spaces starts across all providers in this app session.

`rate_limit_retries` is the extra-attempt budget for a pre-publication HTTP
429, with exponential backoff (1 s doubling to a 60 s cap) and `Retry-After`
precedence. `server_error_retries` is the matching budget for a
pre-publication HTTP 5xx (502, 503, Cloudflare 520, …); the pool is still
tried first, and once every member failed the last member is retried with
backoff (1 s doubling to a 30 s cap) before the error surfaces.
`empty_response_retries` resends the same request when the model stops
cleanly with no text, reasoning or tool call. Each budget is separate from
the others and from the shared reasoning/output-limit recovery; `0` disables
a loop so the failure is immediate.

Budgets count reported input, output, cache-read and cache-write tokens. Global
means this running app and its children, not a persistent account-wide quota.
Session spend is restored from the main transcript's completed turns; historical
child spend is not reconstructed on restart. Each child has its own token cap.
`max_request_tokens` checks approximate input size (serialized UTF-8 bytes / 4).
Turn caps reset on each user input. Caps refuse subsequent requests once spend
reaches the limit; already-running requests can overshoot, and usage missing
from a cancelled/broken transport cannot be counted. These are request admission
controls, not exact billing ceilings.

## Reasoning, output and theme

`[default]` supports `max_tokens`, `reasoning_effort` and `thinking_budget`.
Concrete provider tables may override effort/budget and set output tokens with
`max_output`. Output precedence is provider `max_output`, then the model catalog's
output limit, then `[default].max_tokens` (8192 when omitted). The default is a
fallback; it does not cap a configured provider or model value.

- Anthropic: `max_tokens`, `output_config.effort`, adaptive thinking for an
  effort setting, or an explicit thinking budget (0 disables; otherwise at
  least 1024 and less than output tokens).
A provider-level thinking choice overrides the global thinking choice as a
whole. `reasoning_effort = "auto"` means use the provider default, even when a
global thinking setting exists. The settings UI manages these keys for you.

Inside a conversation, `/reasoning` toggles the effort without a restart:
`/reasoning` shows the current choice, `/reasoning high` applies from the next
request, and `/reasoning auto` removes the override so the configured or
provider default applies again. The command offers the levels the current
model accepts and remembers the choice for this conversation only; use
Settings → the provider's Thinking row to persist a choice across sessions.

- OpenAI-compatible Chat Completions: `reasoning_effort`, with either
  `max_tokens` or `max_completion_tokens`. The built-in OpenAI descriptor uses
  the latter. Numeric `thinking_budget` is rejected on this wire.
- Gemini: `generationConfig.maxOutputTokens` and `thinkingConfig`, accepting
  either a numeric budget or a level, not both. Effort `none` uses budget 0.

These settings do not make every model support reasoning. Choose fields and
values supported by your endpoint/model; unsupported model-specific settings
can still be refused by the server. The current OpenAI wire is Chat Completions,
not Responses. Wire vocabulary references:
[OpenAI reasoning](https://developers.openai.com/api/docs/guides/reasoning),
[Anthropic effort](https://platform.claude.com/docs/en/build-with-claude/effort),
[Gemini thinking](https://ai.google.dev/gemini-api/docs/generate-content/thinking).

```toml
[theme]
variant = "dark" # default | light | dark
```

`dark` and `light` paint Tina's background as well as its text; the terminal
profile can use either background. `default` inherits the terminal's colors.
Changes take effect on the next launch. Tina restores the normal terminal on
exit without changing its profile or palette.

Optional base-color overrides:

```toml
[theme.canvas]
foreground = "38;5;252"
background = "48;5;234"
```

Existing nested theme color overrides merge over the selected variant. Values
are ANSI color-number strings, never arbitrary escape sequences. Settings offers
the variant picker; custom color tables remain editable in TOML.

## Terminal alerts

Terminal alerts are on by default. Settings → Appearance → **Terminal alerts**
applies immediately across conversation panels and persists in global config:

```toml
[terminal]
alerts = true
```

Tina emits a terminal bell once when a response finishes or a new approval
appears. Your terminal determines its tab badge and any sound. History replay,
cancelled responses and ordinary repaints do not alert.

## Input classification

`tina/classification` is enabled by default. If `[plugins].enabled` is explicitly
listed, add that ID or check it in Settings → Plugins → Global scope.
It classifies project questions, instructions and learned categories, then Git
operations for instructions. An Other decision asks the active model to suggest
a reusable category and question in a fresh context, then reclassifies once.
Vocabularies allow 254 named categories plus Other; selection counters and learned
definitions are shared globally in `~/.tina/classification/categories.json`
(beside an explicit `--config` file). `/classification categories` lists them.
Results appear in a live classification panel rather than the status bar.
`/classification` opens it; `/classification hierarchy` opens the execution tree.
F6 hides or shows it. Use Ctrl+G, Tab, Enter to focus, ↑↓ to select a stage or
question, → or Enter to inspect readable checks/results, ← to return, and `h` to switch
between collapsed and expanded checks. Space expands or collapses one classifier.
The hierarchy includes all evaluated choices
and Git questions, match scores, category discovery and dependent retries.
Each classifier shows its name and result on one line, or `[loading]` while
pending. Independent runs appear as siblings; dependent runs are nested, with
triggers available in details. Scores are inside expandable checks. Names are
cyan, loading states blue, unclear results amber and failures red. Scores have muted
bars; high scores do not imply approval. Labels and symbols remain in monochrome.
Short terminals show one summary line per classifier. Details explain the input,
checks, results and context; `r` switches between readable details and raw JSON.
Payloads, partial discovery replies and failures update without blocking the main
agent. The panel shares sidebar space with the plan and yields to dialogs.
The last 32 exchanges are kept in memory for the session; each displayed body is
limited to 65,536 characters. Transport credentials are not recorded. Headless
`/classification` still prints the latest result.
Input predictions never change agent routing or permissions. This work runs in the background and stops on cancellation,
superseding input, timeout or unload.

```toml
[typesafe]
api_key = "${TYPESAFE_API_KEY}"
model = "jev-latest"
# endpoint = "https://api.typesafe.ai/v1/systemone"
```

These keys are read by the classification plugin on each input. A nonempty saved
key wins; otherwise `TYPESAFE_API_KEY` is used. `${VARIABLE}` resolves from the
environment. No credential means unavailable classification and no HTTP request.
This uses the Typesafe judgment API independently of the conversation provider.
Requests have bounded input size. Classification and learning share a 90-second
deadline, with a 60-second timeout for each isolated discovery. Typesafe usage is
separate from conversation spend; discovery uses the normal conversation provider
rates and token limits. Repository indexing and Attractor remain disconnected.

The same plugin checks `exec` and `bash` command formatting and the target paths
of `read`, `write`, `edit`, `ls`, `stat` and `glob` with the configured Typesafe
model **before approval and execution**. Requests include the tool name, the
current task (up to 1,000 characters, with truncation marked), workspace, and
command/program/arguments or file path, plus the relevant review policy. They
exclude conversation history, tool output, the process environment and file-tool
contents. A typed GOOD result continues to normal permission checks.
A typed BAD result returns a tool error asking the conversation model to rewrite
the call with direct executable/arguments, `working_directory`, and only necessary
shell setup. Unnecessary wrappers such as `bash -c 'echo test'` request a rewrite
to direct exec even when short. Explicitly testing Bash itself or requiring
Bash-specific behavior preserves the shell. The bash tool takes the shell body
directly, without another `bash -c` layer. Short pipelines and necessary
environment setup remain valid. The
rewritten call gets fresh format and permission checks; the classifier never
edits or executes tools and never approves access. After two unsuccessful
rewrites in a row, the turn stops rather than looping indefinitely.

File-path checks use lexical resolution against the workspace and up to eight
recent successful file-tool paths (each at most 512 characters, held in this
session's memory). Failed calls and model claims never become successful-path
evidence. The reviewer performs no filesystem probes or symlink resolution.
Malformed required paths return a rewrite error without a classifier request.
Likely typos such as `/VVolumes` or a duplicated workspace directory ask the
main model to verify the intended target and rewrite the call. Paths outside
the workspace and new files are not inherently mistakes. Tina never silently
corrects the path; the rewritten call receives normal permission and existence
checks. Evidence is cleared if the workspace changes and when the session closes.

Settings → Plugins → `tina/classification` includes **Check tool calls before
running** (on by default) and **Tool call check timeout (seconds)** (60 by
default, 1–300). Both support session, workspace and global settings. Missing
Typesafe credentials, an oversized request, transport failure or timeout skips
the format check with a brief notice and retains normal permission checks.
Checks and GOOD/BAD results appear in the classification execution tree as
**Command formatting** or **File path check**, so the verdict's scope is explicit.

## Completion

`Command.complete` is a UI-independent callback owned by the command's plugin.
The TUI queries it for slash-command arguments. Mode, plugins, plans, goals
and update commands provide suggestions; live unloading removes their commands
and completions together. Settings menus filter by typed text, and Tab completes
supported fields such as provider/model lists, plugin IDs and effort values.

For shell completion:

```sh
# bash: source generated output
source <(tina --completion bash)
# zsh: after compinit
source <(tina --completion zsh)
# fish
tina --completion fish | source
```

Shell completion covers flags, paths and shell names. It does not start the
app or query session IDs. `@` file completion remains available in the prompt.

## Plugin selection migration (0.9.6)

`[plugins] selection_version = 2` makes `enabled` the complete plugin selection.
Legacy lists without this marker retain their formerly implicit base plugins.
Saving global plugin checkboxes writes the complete selection and this marker.
Workspace and session overrides retain their precedence over global settings.
Settings explain capability dependencies before allowing a provider to be disabled.

`tina/system-instruction` replaces `tina/persona`; old enabled lists and overrides
are read using the new name. `tina/step-limit` is optional; the loop has no built-in
step ceiling. Human approval requests have no timeout by default.
