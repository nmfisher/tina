# Settings: hide settings owned by disabled plugins

Status: done.

## Change

`packages/tina_tui/lib/src/settings_browser.dart`
- `_SettingRow.dormant` marks rows owned by a plugin whose `/enabled` switch
  resolves off in the effective settings (`state.read`).
- `_entries()` computes `_disabledOwners()` and marks non-switch rows dormant;
  disabled plugin sections (`SettingsSection`) are skipped.
- `_filter()` excludes dormant rows from browsing, Configure, and search, but
  keeps explicit overrides visible in **Modified**.
- The plugin's own enable switch stays visible (in Plugins / search) so it can
  be re-enabled; its owned fields reappear once it is on.

## Tests

- `apps/tina_cli/test/settings_panel_test.dart`:
  - fixtures now enable `tina/chat-tui` and `tina/session-controls` (the
    plugins whose settings they exercise);
  - `settings of a disabled plugin are hidden until it is enabled` searches
    "Working context budget" and expects no matches;
  - `enabling a plugin reveals its settings in search` sets
    `[plugins.overrides] "tina/dynamic-context" = true` and finds it.
- `apps/tina_cli/test/plugin_settings_panel_test.dart`: fixture enables
  `tina/session-controls` and `tina/chat-tui`.
- Suites pass: `settings_panel_test`, `plugin_settings_panel_test`,
  `settings_contributions_test`, `scoped_settings_test`,
  `settings_management_test`, `packages/tina_tui` tests; analyze clean.

Docs: `docs/engine2-settings.md` updated (hidden until enabled, switch stays
searchable, overrides remain in Modified).
