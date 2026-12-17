---
id: tin-p1ug
status: open
deps: []
links: [tin-o2ut]
created: 2026-12-17T00:00:00Z
type: bug
priority: 1
assignee: tina
tags: [wasm, settings, plugins, persistence, host]
---
# A Settings > Plugins toggle did not survive a host restart

Reported on the released v0.10.33 wasm host: toggling the **system
instruction** plugin ON shows ON when the settings menu reopens, and OFF
after quitting and restarting tina-wasm-host. Branch
`asb/wasm-provider-and-toggle-fixes`, commit `b0c8dc9d`. Nothing pushed.

## Diagnosis (the write path and the read path, file:line)

What the toggle writes today — nothing that outlives the instance:

1. The TUI Plugins panel toggles in the **session** scope by default
   (`packages/tina_tui/lib/src/settings_panel.dart:55`; the toggle is
   `settings.update(_scope, {id: enabling})` at `:500-504`).
2. `ScopedSettings.update` → `backend.write(SettingScope.session, …)`
   (`tina_settings.dart:224-250`) → `PreloadedSettingsBackend.write`:
   the session layer is an **in-memory map**
   (`preloaded_settings_backend.dart:78-83` — the old file's lines).
3. The other scopes did not help either: a global or workspace write went
   `PreloadedAppIo.writeText`, which is `_files[path] = contents` — the
   preloaded **snapshot**, in memory (`preloaded_app_io.dart:94-95`; the
   header said it outright: "writes held in memory … the deviation is
   recorded in the stage-5 notes").
4. The host preopens the user's config tree **read-only**
   (`host/src/policy.rs:500-511`): the global config cannot be written from
   the guest at all.
5. Startup: `PreloadedAppIo.load` reads the REAL files (`preloaded_app_io.dart:152`),
   including the workspace's `.tina/config` (`bin/tui.dart:129-136`,
   `roots: [configRoot, '.tina']`) — a real load, not defaults. But nothing
   had written them. The session layer comes back only on a resume
   (`TINA_ENGINE_RESUME` → `restoreSessionSettings`, `tui.dart:176-179`);
   a plain restart is a fresh session.

So of the brief's three candidates: not an ephemeral mount (the workspace
and its `.tina` persist), not a startup that only preloads defaults — the
toggle never reached either the settings TOML or the session log's
restorable layer. The `wasi_session_store` was not involved: it writes the
session log at shutdown, and the session layer is not restored from it on a
plain restart.

## Fix

The one settings file the guest can persist is the workspace's
`.tina/config`, and boot already loads it — so that is where plugin
enablement goes.

- `packages/libraries/tina_wasm/lib/src/preloaded_settings_backend.dart`
  is now its own library (it needs the `AppIo` interface, not the
  component model — which also makes it testable on the plain VM):
  - a **workspace**-layer write is handed to a `SettingsFileWriter`, which
    replaces the file whole;
  - a plugin enable toggle made for the **session** is **mirrored** into the
    workspace layer — both directions; a removed session override removes
    the mirrored entry, so inheritance is restored on both layers;
  - **change-gated**: a write is handed over only when the file's text
    would change (vs. what boot loaded and what is already queued) — nothing
    is rewritten per tick, per turn, or when a resumed session re-applies
    the settings it already saved (the #1641 guard);
  - **serialized**: a later write never overtakes an earlier one; a failed
    write is reported through `onPersistError`, and the session keeps
    working (the snapshot is already updated);
  - global-layer writes still land in the snapshot only — that tree cannot
    be written from here (stated, not worked around).
- `settings_file_writer.dart` (new): the `SettingsFileWriter` interface.
- `wasi_settings_file_writer.dart` (new): the implementation over the
  workspace preopen — the whole content to `<path>.tmp`, then ONE rename
  over the target (WASI's `descriptor.rename-at`, which the bindings have),
  so a boot never reads a half-written settings file; the `.tina` directory
  is created if the workspace has none.
- `bin/tui.dart`, `bin/engine.dart`: both composition roots construct the
  writer and hand it to the backend; errors go to the host's stderr.

Decision surfaced: the mirror is scoped to plugin `/enabled` settings
(the brief's subject). Other session-scope settings (the model choice,
modes) stay session-only, as before.

## Follow-up: the architecture policy (CI on main, run 49979783653)

**What broke.** `PreloadedSettingsBackend` — a `packages/libraries/tina_wasm/lib/src`
source — imported the application (`package:tina/src/{app_io,config_document,
settings_catalog,settings_stack,settings_surface}.dart`). Before `b0c8dc9d`
those imports sat on `preloaded_app_io.dart` as baseline exceptions (A09);
the split moved them to a new file, so 25 baseline entries went stale and
37 `package-direction` / `public-api` violations appeared. The rule: a
library package must not import the application — the application is
terminal, the composition root.

**Restructure (the direction fixed in code, not baselined).** The backend is
application code — it implements the application's own settings surface —
so it moved to `apps/tina_cli/lib/src/preloaded_settings_backend.dart` and
is exported from the application's public `apps/tina_cli/lib/session.dart`,
beside the session assembly and the native backend's home. The wasm package
keeps what is wasm: `PreloadedAppIo` (the application's `AppIo` seam) and
`WasiSettingsFileWriter`. The writer seam is a function type the
application declares (`WorkspaceSettingsWriter`): nothing but a function
crosses the boundary, so no shared package was needed. The two composition
roots import the backend from `package:tina/session.dart` and pass
`.replace` — two baseline entries of the existing A09 class. The
`SettingsFileWriter` interface file is gone. The tests moved with the
backend: `preloaded_settings_backend_test.dart`, and the TOML test (was the
wasm package's `storage_confinement_test.dart`), now in the application's
suite.

**Baseline:** 74 → 48 entries — 28 removed (the 25 the brief names, plus
the 3 belonging to the TOML test once it moved) and 2 added.

**Verified locally:** `import_boundary_test` 15/15; the repository suite
65/65; the application's two backend test files 8/8 (the toggle survives
the restart both ways, inheritance, change-gating, serialization, a failed
write); `tina_wasm` on the VM 73 passed (one pre-existing wasm-only load
failure). Not verifiable here: the wasm compile and the component boot.

## Verified locally

`packages/libraries/tina_wasm/test/preloaded_settings_backend_test.dart`
(new, 7, plain VM): the real `PreloadedSettingsBackend` and
`ScopedSettings` booted **twice over the same "disk"** — a snapshot AppIo
that copies the disk at boot and keeps its own writes (what `PreloadedAppIo`
does), and a writer that writes the disk back:

| Case | Result |
| --- | --- |
| toggle ON in boot 1 → file carries it → boot 2 reads it from the workspace layer, session layer empty | pass |
| OFF in boot 1 → boot 2 off (explicit) → ON → boot 3 on | pass |
| restore inheritance in the same session → the mirrored entry is gone | pass |
| in a later boot, a session reset is a no-op (the value is inherited); a workspace-scope reset removes it and persists | pass |
| change-gated: a model choice writes nothing; a resumed session re-applying saved values writes nothing; a new value writes once | pass |
| two quick toggles → both on disk, in order | pass |
| a failing write is reported; the toggle holds in the instance | pass |

`tina_wasm` on the VM: 80 passed; the two load failures are the wasm-only
test files that import the component bindings and cannot load on the VM at
all (pre-existing, as the package's own test comment records).
`dart analyze` for the package: no issues.

## CI must confirm

- The `WasiSettingsFileWriter` on the real host filesystem: `writeFile` to
  `.tina/config.tmp` then `rename-at` — the bindings have the call, the
  container cannot exercise it.
- The full component boot: `bin/tui.dart` and `bin/engine.dart` compile to
  wasm (both roots changed) and, under wasmtime, the end-to-end sequence
  the report describes — toggle ON, restart the host, still ON; OFF, still
  OFF. A wasm compile is not possible in this container: both roots fail
  on an UNTOUCHED checkout with `Compiler failure: Import
  component.implicitImport_timelineReportTaskEvent is not registered in
  ABI` (the dart_notcurses link hook against this wasm_tools ABI registry);
  `dart analyze` of the package is clean, which is all it can show here.
- The resume path (`TINA_ENGINE_RESUME`) re-applying saved session settings
  does not rewrite the file.

## Not verified locally

The WASI writer itself and the component boot (no wasm runtime exercise of
the guest here); the host's view of `.tina/config.tmp` under a read-only
workspace (an unwritable workspace leaves the toggle session-only and
reports "could not save the workspace settings").
