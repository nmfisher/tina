# Scoped settings

`tina_settings` is a pure Dart library in `packages/libraries`. Plugins declare
typed, namespaced `SettingDefinition`s on their `PluginDefinition.settings`.
Definitions are available without constructing or enabling a plugin. The engine
has no settings dependency; the host supplies each session's `ScopedSettings` to
the plugins that need it.

## Editing and inheritance

Open a category with `/settings limits`, or search with `/settings thinking`
or `/settings zai`. Tab completes names at the chat prompt. In the browser,
type to search all categories, including providers and models. A disabled
plugin's own settings stay hidden until the plugin is enabled; its switch
remains searchable in **Plugins**. Explicit overrides of a disabled plugin's
settings still appear in **Modified**. Escape clears the search before closing
the browser. Returning from an editor keeps the query and selection.

Use ←/→ to switch categories and ↑/↓, Page Up/Down or the wheel to move
between rows. Click a row to select it and click the selected row to open it.
Enter edits a value. Space toggles a switch. In **Plugins**, Enter opens a
plugin’s settings when available. **Plugin scopes** compares all three scopes.

The header shows the editing scope. Tab cycles through supported scopes.
Global-only rows preserve your preferred scope for other rows. Wide terminals
also show a pane with the effective value and an entry for each supported
scope. The dot marks the active source. Click a scope to edit it. Press `?`
to see the description, inheritance and when the change takes effect.

Open `/settings modified` to see explicit overrides grouped by scope, including
values equal to the inherited value. Ctrl-R removes the highlighted override.
The standalone `--configure` editor writes Global settings. In Wasm the
panel marks in-memory configuration as session only.

### Saving changes

Simple changes such as toggling a switch take effect on confirmation.
**Providers**, **Model profiles** and **Generation** show **Unsaved** while
you edit. Ctrl-S or F2 saves the draft. Escape cancels an unfinished field,
clears a filter or goes back one level. Before leaving a changed draft, choose
**Keep editing** or **Discard changes**. Inside a provider’s advanced settings,
Enter on the generation form stages the changes in the same provider draft.

In a provider’s detail view, press Enter on **API key** or **Auth token**
to replace it. Blank input keeps the current credential. To remove it,
press Ctrl-U on the credential row and confirm, then save the draft.
Base URLs accept HTTP or HTTPS without embedded credentials, a query or a
fragment. **Test connection** sends a GET to the displayed base URL only
when selected. It sends no provider credentials or model prompt. An HTTP
status confirms that a server responded, even if it refused the request.

| Scope | Storage | Applies to |
|---|---|---|
| Session | Opaque settings snapshot in the session log, saved by `tina/persistence` | This conversation; restored on resume |
| Workspace | `<working-directory>/.tina/config` | Conversations in this workspace |
| Global | `~/.tina/config`, or the explicit `--config` file | All conversations using that file |
| Default | Plugin definition | Used when no override exists |

Resolution follows Session → Workspace → Global → Default. Editing a lower scope
shows that scope's resolved value, even if a session override masks it. Global
and workspace changes refresh other open panels immediately; other processes
and external edits are picked up within about one second. File saves preserve
unrelated config/credentials, reject stale snapshots, and replace files atomically.

Scopes define configuration inheritance, not shared usage counters. Requests per
minute and token limits are enforced per conversation and its subagents. Setting
a Global limit supplies the same default to conversations; it does not combine
their counters into a process-wide or cross-process quota.

## Scope eligibility and application

| Setting | Supported scopes | Takes effect |
|---|---|---|
| Request/token limits, output/thinking, step limit, subagent limits | All | Next request/spawn |
| Auto-approval classifier instruction | All | Next classification request |
| Auto-approval classifier timeout (seconds) | All | Next classification request |
| Plugin enablement | All | When idle if live; otherwise restart |
| Default provider/model | Global, Workspace | New conversations; `/model` changes the current one |
| Permission prompts | Global, Workspace | New conversation/restart |
| Theme | Global | Immediately across the terminal |
| Terminal alerts | Global | Immediately for response completion and new approvals |
| MCP servers | Global | Enabled/disabled servers apply at the next message |
| Provider catalog/credentials and MCP server configuration | Global | Existing specialized editors apply their changes; each MCP server collapses into one row that shows its On/Off state and opens its details on Enter |

A plugin lists eligible scopes and explains restrictions with `scopeReason`.

**Permission prompts** chooses where Tina asks you to allow or deny an action.
Keep **This terminal** for normal CLI use. **External app** sends requests to a
connected client that must show and answer them. Permission mode (Approve or
Auto) controls how actions are reviewed separately. Changing the prompt location
applies to new conversations or after restarting Tina.
The editor automatically selects a supported scope when needed.
Actions and temporary controls remain UI contributions with callbacks; they do
not acquire inherited configuration merely because they appear in Settings.
Provider identities/credentials use the specialized Global editor. This pass
does not move credentials into session snapshots or workspace files.

## Plugin API

```dart
final instruction = SettingDefinition<String>(
  id: 'acme/reviewer/instruction',
  label: 'Review instruction',
  description: 'Instruction used by the reviewer on its next request.',
  defaultValue: '',
  kind: SettingKind.text,
  scopes: {SettingScope.session, SettingScope.workspace, SettingScope.global},
  applyAt: ApplyAt.nextRequest,
);

registry.registerDefinition(PluginDefinition<Context>(
  'acme/reviewer',
  (context) => ReviewerPlugin(context.settings),
  description: 'Reviews requested changes.',
  settings: [instruction],
));

// The plugin reads at the request boundary, or subscribes to changes.
final value = settings.read(instruction); // value.value and value.source
settings.set(instruction, 'Use concise reviews', SettingScope.session);
settings.removeOverride(instruction, SettingScope.session);
final detach = settings.watch(instruction, (resolved) => apply(resolved.value));
// Call detach when the plugin unloads/closes.
```

Kinds cover toggles, integers, text, choices and composite objects. Definitions
specify defaults, descriptions, validation, numeric bounds, secret presentation
and application timing. Generic editors are generated from installed metadata.
`ScopedSettingControl` binds immutable `SettingInfo` metadata and a disposable
`SettingsClient` to a plugin's custom `SettingsSection`. Obtain metadata from
`client.snapshot().catalog[id]`; the control never receives the owner's backend.
Existing `SettingAction` and callback controls remain available.
`scopes` on a callback control documents an eligibility restriction; the plugin
still owns its custom storage and callback behavior.

`SettingsBackend` stores encoded values by setting ID. The TUI adapter maps them
to existing TOML keys using optional `configPath` or composite read/write hooks.
New definitions default to `[plugin_config."acme/reviewer"]` plus their last ID
segment. `MemorySettingsBackend` supports tests or embedders. Validation runs
before writes; `watch` receives effective value/origin changes, and returns its
cleanup function. Masked lower-scope changes still refresh the UI without
reapplying the session's effective value.

Frontend clients read `SettingsSnapshot` values, inheritance and application
errors. Snapshot values are deeply immutable; secret fields expose presence
only. `SettingsClient.update` names the scope, setting IDs and expected revision.
It reloads and checks that revision before applying the edit through the existing
owner validation and persistence. A stale edit raises `SettingsConflict`;
closing a client removes only its own subscriptions. Broken editor listeners
cannot abort a successful settings write or silence another client.

## Auto-approval instruction

The classifier instruction field is optional additional guidance. Blank uses
the built-in approval policy; it does not remove the classifier's system prompt.

Open `/settings` → **Mode and auto approval** → **Auto-approval classifier
instruction**. For example: “I'm ok with writing files to any directory outside
the working directory.” Keep Session scope to save it only with this conversation.
The instruction is prepended to every permission classification request,
including constrained-output retries. It is read again for each request, so edits
take effect without restarting. It guides the auto-approval verdict; it does not
change the active mode, grant a remembered permission, or disable the OS sandbox.
The classifier can authorize explicitly requested invocation-only directory
access; persistent folder grants still require a human selection.
Input intent classification is separate from this permission classifier.

**Approver model** (Settings → Models, or a profile's approver leg) routes
permission judgments — and the command-pattern suggestion offered after
approving a command — to a different model, for example a small fast one.
Empty follows the active profile's approver leg, then the conversation's
model. The provider must support structured output; an unsupported model
fails the judgment with a diagnostics error rather than falling back
silently. It is read again per request and supports all scopes. (The old
per-section `classifier_model` setting was removed with v0.10.9; configs
still carrying the key load cleanly and ignore it — set the approver leg
or the Approver model instead.)

**Auto-approval classifier timeout (seconds)** defaults to **60**. Enter a
positive whole number of seconds in the same section. The deadline covers the
entire permission judgment, including a retry after a malformed response. Changes
apply to the next request without restarting; an active request keeps its current
deadline. Session, Workspace and Global scopes are supported.
