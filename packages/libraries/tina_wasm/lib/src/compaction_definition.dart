/// `tina/auto-compact` as the wasm engine's registry mounts it — the
/// same plugin and the context-window settings the native catalog mounts
/// (#131's pre-ceiling behavior), over the same seams: the window is
/// resolved live through the assembly's `currentContextWindow` (the wasm
/// roots start the same `SessionAssembly`, so it is populated there
/// too), the summary request runs on the session's own provider over
/// `tina:http`, and the settings come from the preloaded backend.
///
/// One difference from native, by construction: the native
/// `canCompact` pause applies while agent-managed context is active
/// (the file mirror), and the wasm context plugin has no mirror —
/// nothing is agent-managed here — so compaction stays enabled and,
/// `tina/dynamic-context` being mounted on every wasm session, its projection
/// serves the splice: a working-context snapshot in place of a
/// `CompactedEntry`. By that projection's accept-or-throw contract it
/// serves one splice per session; the plugin then stands down (see
/// `CompactionPlugin`), and a request that still cannot fit gets the
/// policy's typed failure — the fallback `tin-ctxf` shipped, unchanged.
///
/// Portable on purpose: this file has no `dart:_wasm` in its import
/// tree, so the registry imports it and a VM test builds the very
/// definition the registry mounts. (`engine_registry.dart` itself
/// reaches `wasm_components` through the component runtime and loads
/// under dart2wasm only.)
library;

import 'package:tina_compaction/tina_compaction.dart'
    show
        CompactionPlugin,
        compactionOverflowSetting,
        compactionThresholdSetting;
import 'package:tina_dynamic_context/tina_dynamic_context.dart'
    show SnapshotFold, TurnLedger;
import 'package:tina_host/tina_host.dart' show PluginDefinition;
import 'package:tina/src/session_context.dart';

/// The definition, as the wasm registry's list carries it.
PluginDefinition<SessionPluginContext> wasmCompactionDefinition() =>
    PluginDefinition<SessionPluginContext>(
      'tina/auto-compact',
      (c) => CompactionPlugin(
        terminal: c.terminal,
        // See the library doc: no agent-managed context here to pause for.
        canCompact: () => true,
        // As in working-context replay, ignore cleared and abandoned edits.
        hasRestoredProjection: (log) =>
            SnapshotFold.resolve(log, TurnLedger.scan(log), activeTurn: null)
                .live != null,
        readContextWindow: c.currentContextWindow,
        // The setting override: a WRITTEN value is absolute (0 disables
        // automatic compaction); no written value stays window-derived.
        readThresholdOverride: () {
          final settings = c.settings;
          if (settings == null) return null;
          final read = settings.read(compactionThresholdSetting);
          return read.source == null ? null : read.value;
        },
        // On by default: a request that would not fit the window is
        // compacted at the model-call boundary before it is sent.
        readOverflowEnabled: () =>
            c.settings?.read(compactionOverflowSetting).value ?? true,
        // Reserve the projection's single supported splice for overflow.
        readUncachedThreshold: () => 0,
      ),
      settings: [compactionThresholdSetting, compactionOverflowSetting],
      description:
          'Summarizes older conversation history when context grows large to make room for more work. The trigger follows the active model\'s context window (80% by default) and can be overridden in settings; a request that would not fit the window is compacted before it is sent. The wasm build serves one compaction per session through the working context; a request that still cannot fit fails before it is sent.',
      live: true,
    );
