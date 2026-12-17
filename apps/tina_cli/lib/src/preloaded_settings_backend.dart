/// The preloaded settings backend: global and workspace documents from the
/// snapshot, an in-memory session layer, and the shared merge.
///
/// It lives in the application because it implements the application's own
/// settings surface ([ConfigSettingsSurface], [ConfigDocument],
/// [mergeSettingLayers]): a library package must not reach into the app
/// for those (the architecture policy keeps the app as the composition
/// root). What it needs from the wasm side comes through the seams, as
/// values: any [AppIo] (a composition root's preloaded snapshot) and, for
/// persistence, a [WorkspaceSettingsWriter] function. Nothing here touches
/// the component model, so a plain VM test can boot it, restart it over
/// the same files and watch a toggle survive.
///
/// Persistence (the restart gap): the snapshot holds writes in memory by
/// design, and the user's config tree is preopened read-only, so no
/// settings write used to outlive the instance — a plugin toggled on in
/// Settings > Plugins (the panel's default scope is the session) came back
/// off after a host restart. The one file the guest can persist is the
/// workspace's `.tina/config`, and boot already loads it. So:
///
///  - a workspace-layer write is handed to the [WorkspaceSettingsWriter]
///    the composition root supplies, which replaces the file whole
///    (temporary file, then rename);
///  - a plugin enable toggle made for the SESSION is mirrored into that
///    workspace layer — both directions, and a removed override removes
///    the mirrored entry — because the session layer is gone at exit;
///  - a write is handed over only when the file's text would change
///    ([_persistWorkspace]): nothing is rewritten per tick, per turn, or
///    when a resumed session re-applies the settings it already saved.
///
/// Global-layer writes still land in the snapshot only: that tree cannot
/// be written from here.
library;

import 'dart:convert';

import 'app_io.dart';
import 'config_document.dart' show ConfigDocument;
import 'settings_catalog.dart' show mergeSettingLayers;
import 'settings_stack.dart' show GlobalDocumentSource;
import 'settings_surface.dart'
    show CatalogSettingsBackend, ConfigSettingsSurface;
import 'package:tina_settings/tina_settings.dart';
import 'package:tina_tools/portable_tools.dart'
    show CommandApprovalScope, ToolCommandApprovals;
import 'package:toml/toml.dart' as toml;

/// Replaces a settings file with [contents], whole, so the next boot's
/// preload reads it back: the new content goes to a temporary file beside
/// the target first, then one rename replaces it. Under wasm the guest can
/// persist exactly one settings file — the workspace's `.tina/config` (the
/// user's config tree is preopened read-only) — and the composition root
/// supplies this over its filesystem port.
typedef WorkspaceSettingsWriter = Future<void> Function(String path, String contents);


/// The preloaded settings backend: global and workspace documents from
/// the snapshot, an in-memory session layer, and the shared merge.
final class PreloadedSettingsBackend
    implements
        SettingsBackend,
        GlobalDocumentSource,
        ConfigSettingsSurface,
        CatalogSettingsBackend {
  PreloadedSettingsBackend(
    this._io, {
    required this.globalPath,
    required this.workspacePath,
    WorkspaceSettingsWriter? workspaceWriter,
    void Function(Object error)? onPersistError,
  })  : _workspaceWriter = workspaceWriter,
        _onPersistError = onPersistError {
    // What boot found on disk: a workspace write is handed over only when
    // its text differs from this (and from what is already queued).
    _workspaceOnDisk = _io.readTextIfExists(workspacePath);
  }

  final AppIo _io;
  final String globalPath;
  final String workspacePath;
  final WorkspaceSettingsWriter? _workspaceWriter;
  final void Function(Object error)? _onPersistError;
  String? _workspaceOnDisk;
  String? _workspaceQueued;
  Future<void> _workspaceWrites = Future<void>.value();

  /// The workspace write still in flight, if any — awaited by a clean
  /// shutdown and by tests before the "restart".
  Future<void> flushWorkspace() => _workspaceWrites;

  /// Hand [text] for the workspace file to the writer unless it is what
  /// boot loaded or what is already queued: change-gated, serialized
  /// (a later write never overtakes an earlier one), and never thrown
  /// into the caller — the snapshot is already updated; the error is
  /// reported through [onPersistError].
  void _persistWorkspace(String text) {
    final writer = _workspaceWriter;
    if (writer == null || text == _workspaceOnDisk || text == _workspaceQueued) {
      return;
    }
    _workspaceQueued = text;
    _workspaceWrites = _workspaceWrites.then((_) => writer(workspacePath, text)).then((_) {
      _workspaceOnDisk = text;
      if (_workspaceQueued == text) _workspaceQueued = null;
    }, onError: (Object error) {
      if (_workspaceQueued == text) _workspaceQueued = null;
      _onPersistError?.call(error);
    });
  }

  /// A plugin enable toggle made for the session is written into the
  /// workspace layer too, so it survives the restart the session layer
  /// does not: a changed value is set there, a removed override removes
  /// the mirrored entry (inheritance is restored on both layers).
  void _mirrorPluginToggles(
      Map<String, Object?> before, Map<String, Object?> after) {
    final workspace = read(SettingScope.workspace);
    var changed = false;
    for (final definition in _definitions(SettingScope.session)) {
      if (!definition.id.endsWith('/enabled') ||
          definition.configPath.first != 'plugins') {
        continue;
      }
      final id = definition.id;
      if (jsonEncode(after[id]) == jsonEncode(before[id])) continue;
      final value = after[id];
      if (value == null) {
        changed = workspace.remove(id) != null || changed;
      } else {
        workspace[id] = value;
        changed = true;
      }
    }
    if (changed && !_sameFile) write(SettingScope.workspace, workspace);
  }

  @override
  bool get persistsConfiguration => false;

  final Map<String, Object?> _session = {};
  SettingCatalog? _catalog;

  @override
  void bindCatalog(SettingCatalog catalog) => _catalog = catalog;

  Iterable<SettingDefinition<Object>> _definitions(SettingScope scope) =>
      (_catalog?.definitions ?? const <SettingDefinition<Object>>[]).where(
        (definition) =>
            definition.scopes.contains(scope) &&
            (scope != SettingScope.workspace ||
                !_privateSettings.contains(definition.id)),
      );

  static const _privateSettings = {
    'tina/mode/classifier_instruction',
    'tina/tools/read_only_directories',
    'tina/tools/write_directories',
    'tina/tools/allow_reads_outside_workspace',
    'tina/tools/home_caches',
  };

  String? _raw(String path) => _io.readTextIfExists(path);

  @override
  Map<String, Object?> read(SettingScope scope) => scope == SettingScope.session
      ? Map.of(_session)
      : _readSettings(document(scope), scope);

  Map<String, Object?> _readSettings(
    Map<String, dynamic> document,
    SettingScope scope,
  ) => {
    for (final definition in _definitions(scope))
      if (_readValue(document, definition) case final Object value)
        definition.id: value,
  };

  Object? _readValue(
    Map<String, dynamic> document,
    SettingDefinition<Object> definition,
  ) {
    if (definition.readConfig?.call(document) case final Object value)
      return value;
    Object? value = document;
    for (final key in definition.configPath) {
      if (value is! Map) return null;
      value = value[key];
    }
    return value;
  }

  @override
  void write(SettingScope scope, Map<String, Object?> values) {
    if (scope == SettingScope.session) {
      final before = Map<String, Object?>.of(_session);
      _session
        ..clear()
        ..addAll(values);
      _mirrorPluginToggles(before, _session);
      return;
    }
    if (scope == SettingScope.workspace && _sameFile) {
      throw StateError('Global and workspace config refer to the same file');
    }
    final output = document(scope);
    for (final definition in _definitions(scope)) {
      _writeValue(output, definition, values[definition.id]);
    }
    final path = scope == SettingScope.global ? globalPath : workspacePath;
    final text = toml.TomlDocument.fromMap(output).toString();
    _io.writeText(path, text);
    // The snapshot always; the file when it changed and can be written.
    if (scope == SettingScope.workspace) _persistWorkspace(text);
  }

  void _writeValue(
    Map<String, dynamic> document,
    SettingDefinition<Object> definition,
    Object? value,
  ) {
    if (definition.writeConfig case final write?) {
      write(document, value);
      return;
    }
    var table = document;
    for (final key in definition.configPath.take(
      definition.configPath.length - 1,
    )) {
      if (!table.containsKey(key) && value == null) return;
      table = table.putIfAbsent(
        key,
        () => <String, dynamic>{},
      ) as Map<String, dynamic>;
    }
    final key = definition.configPath.last;
    if (value == null) {
      table.remove(key);
    } else {
      table[key] = value;
    }
  }

  bool get _sameFile => globalPath == workspacePath;

  Map<String, dynamic> _parse(String path) {
    final raw = _raw(path);
    if (raw == null) return <String, Object?>{};
    try {
      return toml.TomlDocument.parse(raw).toMap();
    } catch (_) {
      return <String, Object?>{};
    }
  }

  @override
  Map<String, dynamic> globalDocument() =>
      Map<String, dynamic>.from(_parse(globalPath));

  // ---- ConfigSettingsSurface ------------------------------------------------
  //
  // Beyond the workspace settings file (above), nothing touches the
  // host: the permission store is empty, global writes land in the
  // snapshot, and documents/drafts view the snapshot.

  @override
  ToolCommandApprovals get permissionStore => const _NoCommandApprovals();

  @override
  void setPluginInAllScopes(
    ScopedSettings settings,
    SettingDefinition<Object> definition,
    bool? enabled, {
    bool refresh = true,
  }) {
    if (!definition.id.endsWith('/enabled') ||
        definition.configPath.first != 'plugins') {
      throw ArgumentError('All scopes is only available for plugin toggles');
    }
    if (_sameFile)
      throw StateError('Global and workspace config refer to the same file');
    for (final scope in definition.scopes) {
      final values = read(scope);
      if (enabled == null) {
        values.remove(definition.id);
      } else {
        values[definition.id] = enabled;
      }
      write(scope, values);
    }
    if (refresh) settings.reload();
  }

  @override
  Map<String, dynamic> effectiveDocument({
    Map<SettingScope, Map<String, Object?>>? layers,
  }) => mergeSettingLayers(
    globalDocument: globalDocument(),
    layers:
        layers ?? {for (final scope in SettingScope.values) scope: read(scope)},
    definitions: _catalog?.definitions ?? const [],
  );

  @override
  Map<String, dynamic> document(SettingScope scope) => switch (scope) {
    SettingScope.session => {},
    SettingScope.global => _parse(globalPath),
    SettingScope.workspace => _sameFile ? {} : _parse(workspacePath),
  };

  @override
  ConfigDocument draft(
    ScopedSettings settings,
    SettingScope scope, {
    void Function(Map<String, Object?>, Set<String>)? commit,
  }) {
    final initial = effectiveDocument(
      layers: {
        for (final layer in SettingScope.values)
          layer: layer.index < scope.index ? {} : read(layer),
      },
    );
    final before = _readSettings(initial, scope);
    final copy = Map<String, dynamic>.from(
      jsonDecode(jsonEncode(initial)) as Map,
    );
    return ConfigDocument.draft(copy, (modified) {
      final after = _readSettings(modified, scope);
      final updates = {
        for (final entry in after.entries)
          if (jsonEncode(entry.value) != jsonEncode(before[entry.key]))
            entry.key: entry.value,
      };
      final removed = before.keys.toSet().difference(after.keys.toSet());
      if (updates.isEmpty && removed.isEmpty) return;
      if (commit != null) {
        commit(updates, removed);
      } else {
        settings.update(scope, updates, remove: removed);
      }
    });
  }
}

/// The preloaded backend's permission store: nothing is remembered, and
/// nothing can be (approvals under wasm are session answers, not files).
final class _NoCommandApprovals implements ToolCommandApprovals {
  const _NoCommandApprovals();

  @override
  List<Map<String, Object?>> get entries => const [];

  @override
  bool coversAccess(String capability, String target) => false;

  @override
  void revoke(String id, {String? directory}) {}

  @override
  Map<String, Object?> settings(CommandApprovalScope scope) => const {};

  @override
  String? get filePath => null;
}
