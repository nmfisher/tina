import 'app_io.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_llm/tina_llm.dart';
import 'assembly_config.dart';
import 'config_document.dart';
import 'package:tina_settings/tina_settings.dart';

typedef PluginScope = SettingScope;

/// Per-ID precedence: session, workspace, global, built-in defaults. Global
/// `enabled` remains a replacement baseline; overrides never copy that list.
final class PluginSettings<C> {
  PluginSettings(
      {required this.globalPath,
      required this.workspacePath,
      required this.registry,
      this.descriptors = builtinDescriptors,
      this.sessionBaseline,
      this.channelOverride}) {
    reload();
  }
  final String globalPath;
  final String workspacePath;
  final PluginRegistry<C> registry;
  final List<ProviderDescriptor> descriptors;
  final List<String>? sessionBaseline;
  final String? channelOverride;
  final _session = <String, bool>{};
  Map<String, bool> get sessionOverrides => Map.unmodifiable(_session);

  /// Config-enabled plugin ids this binary's registry does not know.
  /// Boot records and skips them - a packaged binary meeting the real
  /// world degrades gracefully instead of refusing a working session.
  /// The interactive toggles below still fail loudly, so a typo surfaces
  /// where the user is acting on it.
  List<String> _skipped = const [];
  List<String> get skippedPluginIds => _skipped;
  void restoreSessionOverrides(Map<String, bool> values) {
    final restored = <String, bool>{};
    for (final entry in values.entries) {
      final id = canonicalPluginId(entry.key);
      // An explicit current name takes precedence over its legacy alias.
      if (entry.key == id || !values.containsKey(id)) {
        restored[id] = entry.value;
      }
    }
    _validate(_global, _workspace, restored);
    _session
      ..clear()
      ..addAll(restored);
  }

  late ConfigDocument _global;
  late ConfigDocument _workspace;

  bool get _sameFile {
    String canonical(String path) => defaultAppIo().canonical(path);
    return canonical(globalPath) == canonical(workspacePath);
  }

  void reload() {
    final global = ConfigDocument.open(globalPath);
    final workspace = _sameFile
        ? ConfigDocument.empty(workspacePath)
        : ConfigDocument.open(workspacePath, workspace: true);
    _validate(global, workspace, _session);
    _global = global;
    _workspace = workspace;
  }

  String _channel(ConfigDocument global, ConfigDocument workspace) =>
      channelOverride ??
      ((workspace.values['plugins'] as Map?)?['approval_channel'] as String?) ??
      ((global.values['plugins'] as Map?)?['approval_channel'] as String?) ??
      defaultApprovalChannel;
  String get channel => _channel(_global, _workspace);
  Map<String, List<String>> get blockingReasons => {
        ...registry.blockingReasons(selected),
        channel: ['Selected place for permission prompts'],
      };
  Set<String> get requiredIds => blockingReasons.keys.toSet();

  /// Provider of each capability among the plugins selected here.
  Map<String, String> get capabilityProviders => {
        for (final id in selected)
          for (final capability in registry.definition(id).provides)
            capability.name: id,
      };

  /// Whether [id] supplies a capability the application itself requires.
  /// Such providers can be promoted into missing scopes but never disabled.
  bool applicationRequired(String id) => registry.requiredCapabilities.any(
      (role) => registry
          .definition(id)
          .provides
          .any((capability) => capability.name == role.name));

  /// Selected plugins that transitively require a capability [id] provides,
  /// ordered so consumers come before the plugins they depend on. Disabling
  /// [id] must disable these in that order to keep every step valid.
  List<String> dependentsOf(String id) {
    final capabilities =
        registry.definition(id).provides.map((c) => c.name).toSet();
    final providers = capabilityProviders;
    bool requires(String consumer, Set<String> visited) {
      for (final dependency in registry.definition(consumer).requires) {
        final provider = providers[dependency.name];
        if (provider == null) continue;
        if (capabilities.contains(dependency.name)) return true;
        if (visited.add(provider) && requires(provider, visited)) return true;
      }
      return false;
    }

    final dependents = <String>{
      for (final consumer in selected)
        if (consumer != id && requires(consumer, {consumer})) consumer
    };
    // Repeatedly emit plugins that no remaining member requires.
    final ordered = <String>[];
    while (dependents.isNotEmpty) {
      final ready = [
        for (final candidate in dependents)
          if (!dependents.any((other) => registry
              .definition(other)
              .requires
              .any((dependency) =>
                  providers[dependency.name] == candidate)))
            candidate
      ];
      // The registry forbids cycles, so this cannot stall.
      ordered.addAll(ready);
      dependents.removeAll(ready);
    }
    return ordered;
  }

  /// Not-selected plugins that must be enabled together with [id],
  /// transitively, ordered so providers come before their consumers.
  List<String> missingDependenciesOf(String id) {
    final providers = capabilityProviders;
    String? toggleableProvider(String capability) {
      final candidates = [
        for (final other in registry.ids)
          if (registry
              .definition(other)
              .provides
              .any((c) => c.name == capability))
            other
      ];
      // Ambiguous capabilities (approval delivery) are selected by role,
      // never toggled; a valid selection never leaves them missing.
      return candidates.length == 1 ? candidates.single : null;
    }

    final missing = <String>[];
    void visit(String plugin) {
      for (final dependency in registry.definition(plugin).requires) {
        final selected = providers[dependency.name];
        // A selected provider's own dependencies are satisfied already.
        if (selected != null) continue;
        final provider = toggleableProvider(dependency.name);
        if (provider == null || missing.contains(provider)) continue;
        missing.add(provider);
        visit(provider);
      }
    }

    visit(id);
    return missing.reversed.toList();
  }

  ({bool enabled, String source}) _state(String id, ConfigDocument global,
      ConfigDocument workspace, Map<String, bool> session,
      {PluginScope scope = PluginScope.session}) {
    if (scope == PluginScope.session && session.containsKey(id))
      return (enabled: session[id]!, source: 'session');
    if (scope == PluginScope.session && sessionBaseline != null)
      return (
        enabled: pluginBaseline(sessionBaseline!).contains(id),
        source: 'session'
      );
    final local = parsePluginOverrides(workspace.values['plugins']);
    if (scope != PluginScope.global && local.containsKey(id))
      return (enabled: local[id]!, source: 'workspace');
    final overrides = parsePluginOverrides(global.values['plugins']);
    if (overrides.containsKey(id))
      return (enabled: overrides[id]!, source: 'global');
    final baseline = (global.values['plugins'] as Map?)?['enabled'] as List?;
    if (baseline != null)
      return (
        enabled: pluginBaseline(baseline.cast<String>(),
                selectionVersion: (global.values['plugins']
                        as Map?)?['selection_version'] as int? ??
                    1)
            .contains(id),
        source: 'global'
      );
    return (enabled: defaultPluginIds.contains(id), source: 'built-in');
  }

  ({bool enabled, String source}) state(String id) => requiredIds.contains(id)
      ? (enabled: true, source: 'required')
      : _state(id, _global, _workspace, _session);

  ({bool enabled, String source}) scopedState(String id, PluginScope scope) =>
      _state(id, _global, _workspace, _session, scope: scope);

  /// Apply one toggle in [scope]. Null removes an override. When enabling
  /// would strand dependencies or disabling would strand consumers, the
  /// affected plugins are toggled in the same logical write, so every
  /// selection the validators see stays valid.
  ///
  /// Throws [StateError] when the application itself needs the plugin (its
  /// consumers cannot be disabled), and [ArgumentError] when a dependency is
  /// an exclusive role, such as approval delivery, which settings toggles
  /// cannot select.
  void apply(String id, bool? enabled, PluginScope scope,
      PluginManager<C> manager) {
    final cascade = <String, bool?>{};
    if (enabled == true) {
      // Providers first so each later enable sees a valid selection.
      for (final provider
          in missingDependenciesOf(id).reversed.followedBy([id])) {
        cascade[provider] = true;
      }
    } else if (enabled == false && selected.contains(id)) {
      // Consumers first so each later disable sees a valid selection.
      for (final consumer in dependentsOf(id).followedBy([id])) {
        if (applicationRequired(consumer)) {
          throw StateError(
              '$id cannot be disabled: ${dependentsOf(id).where(applicationRequired).join(', ')} requires it');
        }
        cascade[consumer] = false;
      }
    } else {
      cascade[id] = enabled;
    }
    for (final entry in cascade.entries) {
      change(entry.key, entry.value, scope);
    }
    manager.select(selected);
  }

  bool? overrideValue(String id, PluginScope scope) {
    if (scope == PluginScope.session) return _session[id];
    final document = scope == PluginScope.global ? _global : _workspace;
    final explicit = parsePluginOverrides(document.values['plugins']);
    if (explicit.containsKey(id)) return explicit[id];
    if (scope == PluginScope.global &&
        (document.values['plugins'] as Map?)?['enabled'] != null)
      return _state(id, _global, _workspace, const {}, scope: scope).enabled;
    return null;
  }

  void applyAll(String id, bool? enabled, PluginManager<C> manager) {
    reload();
    if (_sameFile)
      throw StateError(
          'Global and workspace config are the same file; choose a single scope');
    if (requiredIds.contains(id) &&
        (enabled != true ||
            PluginScope.values
                .every((scope) => scopedState(id, scope).enabled)))
      throw ArgumentError('$id: ${blockingReasons[id]!.join('; ')}');
    if (!registry.ids.contains(id)) throw ArgumentError('unknown plugin: $id');
    final global = _global.fork(), workspace = _workspace.fork();
    final session = Map<String, bool>.of(_session);
    for (final document in [global, workspace]) {
      final table = document.table('plugins');
      if (document == global && table['selection_version'] != 2) {
        table['enabled'] = pluginBaseline(
            (table['enabled'] as List?)?.cast<String>() ?? defaultPluginIds);
        table['selection_version'] = 2;
      }
      final overrides =
          Map<String, dynamic>.from(table['overrides'] as Map? ?? {});
      if (enabled == null) {
        overrides.remove(id);
      } else {
        overrides[id] = enabled;
      }
      table['overrides'] = overrides;
    }
    if (enabled == null) {
      session.remove(id);
    } else {
      session[id] = enabled;
    }
    _validate(global, workspace, session);
    ConfigDocument.saveScopedBatch([global, workspace]);
    _global = global;
    _workspace = workspace;
    _session
      ..clear()
      ..addAll(session);
    manager.select(selected);
  }

  String status(String id, PluginManager<C> manager) =>
      _row(id, manager.host.plugins.any((p) => p.id == id), manager);

  List<String> _selection(ConfigDocument global, ConfigDocument workspace,
          Map<String, bool> session,
          {PluginScope scope = PluginScope.session}) =>
      [
        ...{
          // An unknown channel id is recorded as skipped by _validate;
          // the selection carries only channels the registry knows (the
          // registry falls back to its first registered channel).
          if (registry.ids.contains(_channel(global, workspace)))
            _channel(global, workspace),
          for (final id in registry.ids)
            if (_state(id, global, workspace, session, scope: scope).enabled) id
        },
      ];
  List<String> get selected => _selection(_global, _workspace, _session);
  List<String> get features => selected;

  void _validate(ConfigDocument global, ConfigDocument workspace,
      Map<String, bool> session) {
    global.validate(descriptors: descriptors);
    validateWorkspacePlugins(workspace.values);
    // Unknown enabled plugins degrade gracefully at boot: recorded in
    // [skippedPluginIds], never selected, never fatal - the registry a
    // packaged binary ships is a subset of what a native checkout may
    // know. The interactive toggles (applyAll/change) keep throwing.
    final skipped = <String>{};
    for (final layer in [
      parsePluginOverrides(global.values['plugins']),
      parsePluginOverrides(workspace.values['plugins']),
      session
    ]) {
      for (final id in layer.keys) {
        if (retiredPluginIds.contains(id))
          continue; // Retired UI-only registration.
        if (!registry.ids.contains(id)) {
          skipped.add(id);
          continue;
        }
        if (id == _channel(global, workspace) && layer[id] == false)
          throw ArgumentError('$id is the selected approval channel');
      }
    }
    if (sessionBaseline != null &&
        sessionBaseline!.toSet().length != sessionBaseline!.length) {
      throw ArgumentError('duplicate plugin ID in session selection');
    }
    // Check even disabled/masked baseline entries, so typos cannot hide in config.
    for (final id in [
      ...?((global.values['plugins'] as Map?)?['enabled'] as List?),
      ...?sessionBaseline
    ]) {
      final canonical = canonicalPluginId(id as String);
      if (retiredPluginIds.contains(canonical)) continue;
      if (!registry.ids.contains(canonical)) skipped.add(canonical);
    }
    // The configured approval channel is config-driven like the rest: an
    // unknown channel id records and drops (the registry falls back to
    // its first registered channel), it does not fatal the boot.
    final channel = _channel(global, workspace);
    if (!registry.ids.contains(channel)) skipped.add(channel);
    _skipped = List.unmodifiable(skipped);
    final emptyWorkspace = ConfigDocument.empty(workspace.path);
    registry.validate(_selection(global, emptyWorkspace, const {},
        scope: PluginScope.global));
    registry.validate(
        _selection(global, workspace, const {}, scope: PluginScope.workspace));
    registry.validate(_selection(global, workspace, session));
  }

  /// Validate first, then persist only the requested scope. Stale-file checks
  /// and atomic writes are shared with /settings. Null removes an override.
  void change(String id, bool? enabled, PluginScope scope) {
    reload();
    if (requiredIds.contains(id) &&
        (enabled != true || scopedState(id, scope).enabled))
      throw ArgumentError('$id: ${blockingReasons[id]!.join('; ')}');
    if (!registry.ids.contains(id)) throw ArgumentError('unknown plugin: $id');
    final global = _global.fork(), workspace = _workspace.fork();
    final session = Map<String, bool>.of(_session);
    if (scope == PluginScope.session) {
      if (enabled == null) {
        session.remove(id);
      } else {
        session[id] = enabled;
      }
    } else {
      if (scope == PluginScope.workspace && _sameFile) {
        throw StateError(
            '--config points at the workspace file; use Global scope for that explicit config or choose a separate global file');
      }
      final document = scope == PluginScope.global ? global : workspace;
      final table = document.table('plugins');
      if (scope == PluginScope.global && table['selection_version'] != 2) {
        table['enabled'] = pluginBaseline(
            (table['enabled'] as List?)?.cast<String>() ?? defaultPluginIds);
        table['selection_version'] = 2;
      }
      final overrides =
          Map<String, dynamic>.from(table['overrides'] as Map? ?? {});
      if (enabled == null) {
        overrides.remove(id);
      } else {
        overrides[id] = enabled;
      }
      if (overrides.isEmpty) {
        table.remove('overrides');
      } else {
        table['overrides'] = overrides;
      }
    }
    _validate(global, workspace, session);
    if (scope == PluginScope.global) {
      global.save(descriptors: descriptors);
    } else if (scope == PluginScope.workspace) {
      workspace.saveWorkspace(
          validateSelection: () => _validate(global, workspace, session));
    }
    _global = global;
    _workspace = workspace;
    _session
      ..clear()
      ..addAll(session);
  }

  String describe(PluginManager<C> manager) {
    final loaded = manager.host.plugins.map((p) => p.id).toSet();
    final ids = {...registry.ids, ...requiredIds}.toList()..sort();
    final lines = <String>[
      'Plugin | configured | loaded | source | change',
      for (final id in ids) _row(id, loaded.contains(id), manager),
      'Global: $globalPath',
      'Workspace: $workspacePath',
      'Settings defaults to Global scope. Restore inheritance removes an override.',
      if (manager.lastError != null) manager.lastError!,
    ];
    return lines.join('\n');
  }

  String _row(String id, bool loaded, PluginManager<C> manager) {
    final resolved = state(id);
    final change = changeStatus(id, manager);
    return '$id | ${resolved.enabled ? 'enabled' : 'disabled'} | ${loaded ? 'yes' : 'no'} | ${resolved.source} | $change';
  }

  String changeStatus(String id, PluginManager<C> manager) {
    final loaded = manager.host.plugins.any((plugin) => plugin.id == id);
    final pending = state(id).enabled != loaded;
    final policy = requiredIds.contains(id)
        ? 'required'
        : registry.definition(id).live
            ? 'live'
            : 'restart required';
    return !pending
        ? policy
        : manager.waitingForIdle
            ? 'pending until idle'
            : registry.ids.contains(id) && registry.definition(id).live
                ? 'pending; live update not applied'
                : 'pending restart';
  }
}
