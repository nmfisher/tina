import 'package:tina_settings/tina_settings.dart';

/// The override for the automatic compaction trigger, in absolute
/// estimated input tokens.
///
/// Value semantics (read together with the setting's SOURCE):
/// - no override written (source == null): window-derived — 80% of the
///   active model's context window, resolved live each turn, with the
///   safe 100000 fallback when the window is unknown;
/// - a written positive value: the absolute trigger;
/// - a written 0: automatic compaction disabled — the same `<= 0` rule
///   the explicit [CompactionConfig.thresholdTokens] has always used.
///   `/compact` still works.
final compactionThresholdSetting = SettingDefinition<int>(
    id: 'tina/auto-compact/threshold_tokens',
    label: 'Auto-compaction threshold',
    description:
        'Estimated input tokens that trigger automatic compaction. '
        'Default: 80% of the active model\'s context window, read live '
        'each turn (100000 when the window is unknown). Set an absolute '
        'token count to override; 0 disables automatic compaction. '
        '/compact still works when disabled.',
    defaultValue: 0,
    kind: SettingKind.integer,
    minimum: 0,
    applyAt: ApplyAt.nextRequest);

/// Whether a request that would not fit the model's context window is
/// compacted at the model-call boundary, before it is sent — the
/// last-chance compaction inside a turn, where the between-turns
/// trigger never runs (a tool-looping turn grows with every round).
/// Default on. Off leaves only the between-turns trigger, and a request
/// that projects past the window fails before it is sent.
final compactionOverflowSetting = SettingDefinition<bool>(
    id: 'tina/auto-compact/compact_on_overflow',
    label: 'Compact before the context overflows',
    description:
        'When the next request would not fit the model\'s context window, '
        'summarize older history at that boundary so it fits, instead of '
        'letting the request fail. On by default. Off keeps only the '
        'turn-end trigger.',
    defaultValue: true,
    kind: SettingKind.toggle,
    applyAt: ApplyAt.nextRequest);

/// An efficiency threshold for models with no reported prefix-cache hits.
final uncachedCompactionThresholdSetting = SettingDefinition<int>(
    id: 'tina/auto-compact/uncached_threshold_tokens',
    label: 'Uncached context threshold',
    description: 'When an acting-model request reports this many input tokens '
        'and no cache reads or writes, compact older history before the next '
        'request, even on a model with a much larger window. 0 disables this '
        'efficiency trigger. Ordinary overflow compaction still applies.',
    defaultValue: 120000,
    kind: SettingKind.integer,
    minimum: 0,
    applyAt: ApplyAt.nextRequest);
