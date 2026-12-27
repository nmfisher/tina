part of 'settings_panel.dart';

/// Both browsing and filtering select these same actions. Only public labels,
/// identifiers and aliases enter the search index.
final class _SettingRow {
  _SettingRow(this.category, this.group, this.id, this.label,
      {this.field,
      this.open,
      this.description = '',
      this.value = '',
      this.owner,
      this.scopes = const {},
      this.plugin = false,
      this.toggle = false,
      this.searchOnly = false,
      this.dormant = false,
      String aliases = ''})
      : terms = '$label $id $group $category $aliases'
            .toLowerCase()
            .replaceAll('_', ' ');

  final String category, group, id, label, description, value, terms;
  final String? owner;
  final SettingInfo? field;
  final Set<SettingScope> scopes;
  final Future<void> Function()? open;
  final bool plugin, toggle, searchOnly;

  /// Owned by a plugin that is off in the effective settings. Hidden from
  /// browsing and search; explicit overrides still appear in Modified.
  final bool dormant;
}

final class _SettingsBrowser {
  _SettingsBrowser(this.panel, this.sections) {
    if (panel.configure)
      selections['Models'] = 'tina/session-controls/default_model';
  }
  final SettingsPanel panel;
  final SettingsRegistry? sections;
  SettingsManagement get management => panel._management;
  SettingsSnapshot get state => panel._state;

  static const _global = {SettingScope.global};
  static const _categories = [
    'Models',
    'Providers',
    'Limits',
    'Appearance',
    'Permissions',
    'Plugins',
    'MCP servers',
    'Modified',
  ];
  late List<String> categories;
  late Map<String, PluginSettingInfo> plugins;
  late List<_SettingRow> catalog;
  List<_SettingRow> rows = [];
  final Map<String, String> selections = {};
  String category = 'Models', query = '';
  String? configuring;
  // A plugin drill-down owns its own query. Returning restores the exact
  // result (including a scope-specific row in Modified).
  ({String query, String id, String? beforeSearch})? _parent;
  String? _beforeSearch;

  void _leavePlugin() {
    configuring = null;
    query = _parent?.query ?? '';
    final id = _parent?.id;
    _beforeSearch = _parent?.beforeSearch;
    _parent = null;
    _filter(keep: id);
  }

  void _search(String text) {
    if (query.isEmpty) _beforeSearch = current?.id;
    query = text;
    _filter(keep: query.isEmpty ? _beforeSearch : null);
  }

  final _list = DialogList();
  final _scopeRows = <int, SettingScope>{};
  int _sideWidth = 0, _paneStart = 0;
  bool get _modified =>
      category == 'Modified' && query.isEmpty && configuring == null;
  int selected = 0;
  bool moved = false;
  _SettingRow? get current => rows.isEmpty ? null : rows[selected];

  String _category(String owner) => switch (owner) {
        'tina/providers' || 'tina/session-controls' || 'tina/consult' =>
          'Models',
        'tina/mcp' => 'MCP servers',
        'tina/mode' || 'tina/tools' || 'tina/approvals' => 'Permissions',
        'tina/step-limit' ||
        'tina/turn-policy' ||
        'tina/subagents' ||
        'tina/goals' ||
        'tina/dynamic-context' ||
        'tina/auto-compact' =>
          'Limits',
        'tina/chat-tui' || 'tina/console' => 'Appearance',
        _ => owner.startsWith('tina/providers/') ? 'Models' : 'Plugins',
      };

  String _name(String owner) {
    if (!owner.startsWith('tina/')) return owner;
    final name = owner.substring(5).replaceAll('-', ' ');
    return switch (name) {
      'mcp' => 'MCP',
      'mcp tui' => 'MCP interface',
      'chat tui' => 'Chat interface',
      _ => name[0].toUpperCase() + name.substring(1),
    };
  }

  _SettingRow _definition(SettingInfo d, {bool dormant = false}) {
    final plugin =
        d.id.endsWith('/enabled') && d.configPath.firstOrNull == 'plugins';
    final generation = d.owner.startsWith('tina/providers/') &&
        (d.id.endsWith('/thinking') || d.id.endsWith('/max_output'));
    final limits = d.configPath.firstOrNull == 'limits';
    final category = plugin
        ? 'Plugins'
        : limits
            ? 'Limits'
            : _category(d.owner);
    final group = switch (category) {
      'Plugins' when plugin => 'Installed plugins',
      'Limits' when limits => d.id.contains('tokens') ? 'Tokens' : 'Requests',
      'Models' when d.id == 'tina/session-controls/default_model' => 'Defaults',
      'Models' when generation => 'Generation · ${d.owner.split('/').last}',
      'Models' => 'Conversation',
      'Appearance' => 'Terminal',
      _ => _name(d.owner),
    };
    final label = plugin
        ? _name(d.owner)
        : switch (d.id) {
            'tina/session-controls/default_model' => 'Default model',
            _ => d.label.replaceFirst(' (conversation override)', ''),
          };
    return _SettingRow(category, group, d.id, label,
        field: d,
        scopes: panel.configure ? _global : d.scopes,
        owner: d.owner,
        plugin: plugin,
        dormant: dormant,
        aliases: [
          d.label,
          if (limits) 'Request and token limits',
          if (d.id == 'tina/chat-tui/terminal_alerts')
            'notifications bell sound',
          if (generation)
            d.id.endsWith('/thinking')
                ? 'reasoning effort'
                : 'output limit max tokens',
        ].join(' '),
        description: plugin
            ? plugins[d.owner]?.description ?? d.description
            : d.description,
        toggle: d.kind == SettingKind.toggle,
        open: generation
            ? () => _generation(d)
            : d.id == 'tina/session-controls/default_model'
                ? () => _draft(defaultModel: true)
                : null);
  }

  /// Plugin owners whose enable switch resolves off in the effective scope.
  /// Their settings stay in the catalog (and config) but are not browsed
  /// until the plugin is enabled; the switch itself stays visible.
  bool _enabledSwitch(SettingInfo d) =>
      d.id.endsWith('/enabled') && d.configPath.firstOrNull == 'plugins';

  /// Owners with an enable switch that reads off in the effective settings
  /// (session → workspace → global → default). Their other settings are
  /// hidden from browsing; enabling the plugin reveals them again.
  Set<String> _disabledOwners() => {
        for (final d in state.catalog.definitions)
          if (_enabledSwitch(d) &&
              !(plugins[d.owner]?.enabled ?? (state.read(d).value == true)))
            d.owner
      };

  Iterable<_SettingRow> _entries() sync* {
    final disabled = _disabledOwners();
    final definitions = state.catalog.definitions
        .where(
            (d) => !panel.configure || d.scopes.contains(SettingScope.global))
        .map((d) => _definition(d,
            dormant: disabled.contains(d.owner) && !_enabledSwitch(d)))
        .toList();
    // Keep the most common edits first. Each catalog field appears once.
    for (final id in const [
      'tina/providers/main_model',
      'tina/providers/subagent_model',
      'tina/providers/approver_model',
      'tina/providers/profile',
      'tina/session-controls/reasoning'
    ]) {
      yield* definitions.where((r) => r.id == id);
      definitions.removeWhere((r) => r.id == id);
    }
    yield _SettingRow('Models', 'Defaults', 'profiles', 'Model profiles',
        scopes: _global,
        value: 'Manage ›',
        open: panel._openProfileTable,
        description: 'Edit named sets of main, subagent and approver models.');
    yield* definitions
        .where((r) => r.id == 'tina/session-controls/default_model');
    definitions
        .removeWhere((r) => r.id == 'tina/session-controls/default_model');
    yield _SettingRow(
        'Providers', 'Catalog', 'providers', 'Providers and models',
        scopes: _global,
        value: 'Manage ›',
        open: _draft,
        aliases: 'api key base url credentials context window',
        description:
            'Manage providers, credentials, endpoints, models and context windows.');
    for (final provider in management.providerCatalog) {
      yield _SettingRow(
          'Providers',
          provider.configured ? 'Configured' : 'Available',
          'provider/${provider.id}',
          provider.name,
          scopes: _global,
          value:
              '${provider.models.length} ${provider.models.length == 1 ? 'model' : 'models'} ›',
          aliases: 'api key base url',
          description: provider.id,
          open: () => _draft(provider: provider.id));
      for (final model in provider.models.entries) {
        yield _SettingRow('Providers', provider.name,
            'model/${provider.id}/${model.key}', model.value,
            scopes: _global,
            searchOnly: true,
            value: provider.name,
            description: '${provider.id}/${model.key}',
            open: () => _draft(provider: provider.id, model: model.key));
      }
    }
    if (management.hasCommandApprovals) {
      yield _SettingRow(
          'Permissions', 'Approvals', 'remembered', 'Remembered permissions',
          open: panel._manageCommandApprovals,
          value: 'Manage ›',
          description:
              'Review remembered commands and edit project permission instructions.');
    }
    final switches = definitions.where((r) => r.plugin).toList()
      ..sort((a, b) => a.label.compareTo(b.label));
    yield* switches;
    if (!panel.configure)
      yield _SettingRow('Plugins', 'Advanced', 'plugin-scopes', 'Plugin scopes',
          open: panel._scopedPlugins,
          value: 'Compare ›',
          description:
              'Compare and change plugin selection across all scopes.');
    final groups = <String, List<_SettingRow>>{};
    for (final row in definitions.where((r) => !r.plugin)) {
      (groups[row.group] ??= []).add(row);
    }
    for (final group in groups.values) {
      yield* group;
    }
    for (final section in sections?.sections ?? <SettingsSection>[]) {
      if (disabled.contains(section.id)) continue;
      if (section.id == 'tina/mcp') {
        for (final control in section.build()) {
          yield _SettingRow('MCP servers', section.title,
              '${section.id}/${control.id}', control.label,
              owner: section.id,
              scopes: control.scopes ?? _global,
              value: control is SettingGroup ? control.value() : '›',
              open: () async {
            if (!sections!.contains(section)) return;
            await panel._openControl(
                control, section.build, () => sections!.contains(section));
            management.refresh();
          });
        }
      } else {
        yield _SettingRow(
            _category(section.id), 'Extensions', section.id, section.title,
            owner: section.id, value: 'Configure ›', open: () async {
          await panel._section(sections!, section);
          management.refresh();
        });
      }
    }
  }

  void _reload() {
    final id = current?.id;
    plugins = management.plugins;
    catalog = _entries().toList();
    categories = _categories
        .where((c) => c == 'Modified' || catalog.any((r) => r.category == c))
        .toList();
    if (!categories.contains(category)) category = categories.first;
    if (configuring != null && !_hasSettings(configuring!)) {
      _leavePlugin();
      return;
    }
    _filter(keep: id);
  }

  bool _hasSettings(String owner) =>
      catalog.any((r) => r.owner == owner && !r.plugin && !r.dormant);
  void _filter({String? keep}) {
    final term = query.toLowerCase().replaceAll('_', ' ').trim();
    if (configuring != null) {
      rows = catalog
          .where((r) =>
              r.owner == configuring &&
              !r.plugin &&
              !r.dormant &&
              term.split(RegExp(r'\s+')).every(r.terms.contains))
          .toList();
    } else if (_modified) {
      rows = [
        for (final scope in SettingScope.values)
          for (final row in catalog)
            if (row.field case final field?
                when row.scopes.contains(scope) &&
                    state.hasOverride(field, scope))
              _SettingRow('Modified', scope.name.toUpperCase(),
                  '${scope.name}/${row.id}', row.label,
                  field: field,
                  open: row.open,
                  owner: row.owner,
                  plugin: row.plugin,
                  toggle: row.toggle,
                  description: row.description,
                  dormant: row.dormant,
                  scopes: {scope}),
      ];
      keep ??= selections[category];
    } else if (query.isEmpty) {
      // Keep one entry per plugin. Enter on its switch reveals the owned
      // fields. A section without an enable switch stays directly accessible.
      final switches = {
        for (final r in catalog)
          if (r.plugin) r.owner
      };
      rows = catalog
          .where((r) =>
              r.category == category &&
              !r.searchOnly &&
              !r.dormant &&
              (category != 'Plugins' ||
                  r.plugin ||
                  !switches.contains(r.owner)))
          .toList();
      keep ??= selections[category];
    } else {
      final words = term.split(RegExp(r'\s+'));
      final matches =
          catalog.where((r) => !r.dormant && words.every(r.terms.contains));
      // Prefer names over category, provider and identifier matches.
      final ranked = [
        <_SettingRow>[],
        <_SettingRow>[],
        <_SettingRow>[],
        <_SettingRow>[]
      ];
      for (final row in matches) {
        final label = row.label.toLowerCase();
        ranked[label == term || row.owner == term && row.plugin
                ? 0
                : label.startsWith(term)
                    ? 1
                    : label.contains(term)
                        ? 2
                        : 3]
            .add(row);
      }
      rows = ranked.expand((r) => r).toList();
    }
    final index = rows.indexWhere((r) => r.id == keep);
    selected = index < 0 ? 0 : index;
    moved = false;
  }

  SettingScope _target(_SettingRow row) =>
      row.scopes.isEmpty || row.scopes.contains(panel._scope)
          ? panel._scope
          : SettingScope.values.firstWhere(row.scopes.contains);

  Future<void> _draft(
      {bool defaultModel = false, String? provider, String? model}) async {
    final draft =
        management.openDraft(panel._scope, providerCatalog: !defaultModel);
    try {
      if (!defaultModel) {
        await panel._providers(draft, management.providers,
            provider: provider, model: model);
      } else if (await panel._defaultModel(draft, management.providers) &&
          draft.hasChanges) {
        management.saveDraft(draft);
        panel._saved();
      }
    } finally {
      management.closeDraft(draft);
    }
  }

  Future<void> _generation(SettingInfo field) async {
    final draft = management.openDraft(panel._scope);
    try {
      await panel._generation(draft,
          provider: field.owner.split('/').last,
          focusThinking: field.id.endsWith('/thinking'));
    } finally {
      management.closeDraft(draft);
    }
  }

  Future<void> _activate(_SettingRow row,
      {bool toggle = false, bool reset = false, bool help = false}) async {
    final field = row.field;
    if (!toggle && !reset && !help && row.plugin && _hasSettings(row.owner!)) {
      _parent = (query: query, id: row.id, beforeSearch: _beforeSearch);
      query = '';
      configuring = row.owner;
      _filter();
      return;
    }
    final preferred = panel._scope;
    panel._scope = _target(row);
    final target = panel._scope;
    try {
      await panel._openEntry(
          configuring != null
              ? 'Plugins › ${_name(configuring!)}'
              : row.category,
          () => panel._withinScopes(row.scopes, () async {
                if (help) {
                  final text = [
                    if (row.plugin) row.owner!,
                    if (field != null)
                      panel._definitionHelp(field)
                    else
                      row.description,
                    if (field != null && field.scopeReason.isNotEmpty)
                      field.scopeReason,
                    if (row.plugin) ...?plugins[row.owner]?.blockingReasons,
                  ].join('\n');
                  await panel._help('About ${row.label}', [
                    ...text.split('\n'),
                    '',
                    'Navigation',
                    '↑↓ move   PgUp/PgDn page   Home/End first or last',
                    '←→ categories   Type to search   Esc clear or back',
                    if (row.scopes.length > 1) 'Tab / Shift-Tab change scope',
                    if (field != null && state.hasOverride(field, target))
                      'Ctrl-R remove this override and inherit',
                  ]);
                } else if (row.plugin) {
                  await panel._changePlugin(field!, plugins[row.owner],
                      reset: reset);
                } else if (reset) {
                  if (field != null && state.hasOverride(field, target)) {
                    management.settings.update(target,
                        expectedRevision: state.revision, remove: {field.id});
                    panel._saved();
                  }
                } else if (row.open != null) {
                  await row.open!();
                } else if (field != null) {
                  if (panel.editors.any((editor) => editor.handles(field))) {
                    await panel._contributedValue(field);
                  } else {
                    await panel._editScopedValue(field, browser: this);
                  }
                }
              }));
    } finally {
      panel._scope = preferred;
      panel._paint = null;
      panel._refresh();
      _reload();
    }
  }

  // A space inside a query such as "plugin scopes" must never change
  // configuration just because a plugin currently heads the results.
  bool _spaceToggles(_SettingRow row) {
    if (query.isEmpty || moved) return true;
    final term = query.toLowerCase();
    if (row.owner == term) return true;
    if (rows.any((r) => [r.label, r.group, r.category]
        .any((text) => text.toLowerCase().startsWith('$term ')))) return false;
    return rows.length == 1 || row.label.toLowerCase() == term;
  }

  Future<bool> run(String initialQuery) async {
    _reload();
    final term = initialQuery.trim().toLowerCase();
    if (term.isNotEmpty) {
      final match =
          categories.where((c) => c.toLowerCase() == term).firstOrNull;
      if (match == null) {
        query = initialQuery.trim();
      } else {
        category = match;
      }
      _filter();
    }
    while (!panel._cancelled) {
      panel._paint = paint;
      paint();
      final event = await panel._nextEvent();
      if (event == null) {
        _reload();
        continue;
      }
      final row = current;
      panel._notice = null;
      switch (event) {
        case MouseEvent(action: MouseAction.press):
          final bounds = panel._frame;
          if (!bounds.containsCell(event.row, event.col)) continue;
          final x = event.col - bounds.col - 2;
          final y = event.row - bounds.row;
          if (_scopeRows[y] case final scope? when x >= _paneStart) {
            panel._scope = scope;
          } else if (x >= 0 && x < _sideWidth) {
            final index = y - 2;
            if (index >= 0 && index < categories.length) {
              category = categories[index];
              _filter();
            }
          } else if (x >= _sideWidth && x < _paneStart) {
            final index = _list.hit(event);
            if (index != null) {
              final activate = index == selected;
              _move(index - selected);
              if (activate) await _activate(current!);
            }
          }
        case ControlKey(code: ControlCode.ctrlC):
          return panel._savedSection;
        case EscapeKey():
          if (query.isNotEmpty) {
            _search('');
          } else if (configuring != null) {
            _leavePlugin();
          } else {
            return panel._savedSection;
          }
        case ArrowKey(direction: ArrowDirection.left || ArrowDirection.right):
          if (configuring != null || query.isNotEmpty) {
            if (event.direction == ArrowDirection.left) {
              if (query.isNotEmpty) {
                _search('');
              } else {
                _leavePlugin();
              }
            } else if (row != null && row.plugin && _hasSettings(row.owner!)) {
              await _activate(row);
            }
            continue;
          }
          final delta = event.direction == ArrowDirection.right ? 1 : -1;
          category = categories[
              (categories.indexOf(category) + delta) % categories.length];
          _filter();
        case EditingKey(action: EditingAction.home || EditingAction.end):
        case ArrowKey():
        case ScrollEvent():
          _move((_list.move(event, selected, rows.length) ?? selected) -
              selected);
        case ControlKey(code: ControlCode.tab || ControlCode.backtab):
          if (row != null && row.scopes.length > 1) {
            final allowed =
                SettingScope.values.where(row.scopes.contains).toList();
            panel._scope = allowed[(allowed.indexOf(_target(row)) +
                    (event.code == ControlCode.tab ? 1 : -1)) %
                allowed.length];
          }
        case ControlKey(code: ControlCode.enter):
          if (row != null) await _activate(row);
        case ControlKey(code: ControlCode.ctrlR):
          if (row?.field != null) await _activate(row!, reset: true);
        case CharInput(text: '?'):
          if (row != null) await _activate(row, help: true);
        case CharInput(text: ' ')
            when row != null && row.toggle && _spaceToggles(row):
          await _activate(row, toggle: true);
        case CharInput():
        case PasteInput():
        case ControlKey(code: ControlCode.backspace):
        case EditingKey(action: EditingAction.killToStart):
          final next = DialogList.filter(event, query);
          if (next != null && next != query) _search(next);
        default:
          break;
      }
    }
    return panel._savedSection;
  }

  void _move(int delta) {
    if (rows.isEmpty) return;
    selected = (selected + delta).clamp(0, rows.length - 1);
    moved = true;
    if (query.isEmpty && configuring == null)
      selections[category] = current!.id;
  }

  Future<int?> choose(SettingInfo field, Object? value) async {
    final options = field.choices;
    if (options.isEmpty) return null;
    var index = options.indexOf(value.toString()).clamp(0, options.length - 1);
    var filter = '';
    String label(int i) => field.choiceLabels[options[i]] ?? options[i];
    panel._paint = () => paint(
        choice: label(index),
        choicePosition: '${index + 1}/${options.length}',
        alternatives: [
          if (index > 0) '← ${label(index - 1)}',
          '[${label(index)}]',
          if (index + 1 < options.length) '${label(index + 1)} →',
        ].join('  '));
    while (!panel._cancelled) {
      panel.repaint();
      final event = await panel._nextEvent();
      switch (event) {
        case EscapeKey():
        case ControlKey(code: ControlCode.ctrlC):
          return null;
        case ControlKey(code: ControlCode.enter):
          return index;
        case EditingKey(action: EditingAction.home || EditingAction.end):
          index = event.action == EditingAction.home ? 0 : options.length - 1;
          filter = '';
        case ArrowKey(
            direction: ArrowDirection.pageUp || ArrowDirection.pageDown
          ):
          index =
              event.direction == ArrowDirection.pageUp ? 0 : options.length - 1;
          filter = '';
        case ArrowKey(:final direction):
          final previous = direction == ArrowDirection.up ||
              direction == ArrowDirection.left;
          index = (index + (previous ? -1 : 1)) % options.length;
          filter = '';
        case CharInput(:final text):
        case PasteInput(:final text):
          filter += text.toLowerCase();
          final match = options
              .asMap()
              .keys
              .where((i) => label(i).toLowerCase().startsWith(filter))
              .firstOrNull;
          if (match != null) {
            index = match;
          } else {
            filter = '';
          }
        default:
          break;
      }
    }
    return null;
  }

  int get _body => (panel._frame.height - (panel._frame.height >= 6 ? 5 : 4))
      .clamp(1, SettingsPanel._menuMaxHeight);
  int get _details => _body >= 10
      ? 4
      : _body >= 6
          ? 2
          : _body >= 3
              ? 1
              : 0;
  int get _room => _body - _details;

  String _cell(String text, int width) {
    final clipped = clipDialogText(text, width);
    return clipped + ' ' * (width - visibleWidth(clipped));
  }

  String _value(_SettingRow row) {
    final field = row.field;
    if (field == null) return row.value;
    final resolved = state.read(field, scope: _target(row));
    return _formatted(row, resolved.value, isDefault: resolved.source == null);
  }

  String _formatted(_SettingRow row, Object? value, {bool isDefault = false}) {
    final field = row.field!;
    if (row.plugin && plugins[row.owner]?.required == true && value == true)
      return 'Required';
    if (field.configPath.firstOrNull == 'limits' &&
        value == 0 &&
        field.id.endsWith('_tokens')) return 'Unlimited';
    if (field.id.endsWith('/max_output') && isDefault) return 'Automatic';
    if (value == '' && !field.secret) {
      return field.id.endsWith('_model') ? 'Follow profile' : 'Default';
    }
    return panel._settingValue(field, value);
  }

  String _detail(_SettingRow row) {
    final field = row.field;
    if (field == null) return row.scopes.isEmpty ? row.group : 'Global only';
    final target = _target(row);
    final resolved = state.read(field, scope: target);
    final active = state.read(field);
    final masked = active.source != null && active.source!.index < target.index;
    final source = masked
        ? 'Overridden by ${active.sourceLabel} · Active ${_formatted(row, active.value)}'
        : resolved.source == target
            ? 'Set here'
            : 'Inherited from ${resolved.sourceLabel}';
    final when = row.plugin ? plugins[row.owner]?.status : null;
    return [
      source,
      when ?? panel._applyLabel(field.applyAt),
      if (state.hasOverride(field, target)) 'Ctrl-R inherit',
      if (row.plugin) field.owner,
    ].join(' · ');
  }

  void paint(
      {TextLineInput? input,
      String? choice,
      String? choicePosition,
      String? alternatives,
      String? error}) {
    final row = current;
    final field = row?.field;
    final editing = input != null || choice != null;
    final width = panel._contentWidth;
    final room = _room;
    final sidebar = width >= 74 &&
        room >= categories.length &&
        query.isEmpty &&
        configuring == null;
    final col = _sideWidth = sidebar ? 19 : 0;
    final showScopes =
        field != null && width >= 92 && room >= 7 && !panel.configure;
    _scopeRows.clear();
    _paneStart = width - (showScopes ? 33 : 0);
    final right = _paneStart - col;
    _list.begin(panel._frame, room);
    final labelWidth = ((right - 2) * .55).floor().clamp(1, 43);
    final valueWidth =
        (right - labelWidth - 3).clamp(1, SettingsPanel._menuWidth);
    String focus(String text) =>
        panel.screen.colorize(panel.screen.theme.border.focus, text);
    final records = <({String? header, int index})>[];
    String? previous;
    var position = 0;
    for (var i = 0; i < rows.length; i++) {
      final item = rows[i];
      final group =
          query.isNotEmpty && configuring == null ? item.category : item.group;
      if (room >= 5 && group != previous)
        records.add((header: group, index: -1));
      previous = group;
      if (i == selected) position = records.length;
      records.add((header: null, index: i));
    }
    final first = _list.first(position, records.length);
    final body = <String>[];
    (int, int)? cursor;
    for (var i = 0; i < room; i++) {
      var prefix = '';
      if (sidebar) {
        final name = i < categories.length ? categories[i] : '';
        final active = category == name;
        final tab = _cell('${active ? "›" : " "} $name', 16);
        prefix = '${active ? focus(tab) : tab} │ ';
      }
      if (i + first >= records.length) {
        body.add(prefix +
            (i == 0
                ? (_modified
                    ? 'No overrides set'
                    : 'No matches · Esc clears search')
                : ''));
        continue;
      }
      final record = records[i + first];
      if (record.header != null) {
        body.add(prefix + focus(clipDialogText(record.header!, right)));
        continue;
      }
      _list.mark(i + (panel._frame.height >= 6 ? 2 : 1), record.index);
      final item = rows[record.index];
      final active = record.index == selected;
      var value = _value(item);
      if (active && input != null) {
        final view = textFieldView(input,
            width: valueWidth,
            numeric: field?.kind == SettingKind.integer,
            secret: field?.secret ?? false);
        value = view.text;
        cursor = (1 + i, col + labelWidth + 3 + view.cursorColumn);
      }
      if (active && choice != null) value = '‹ $choice ›';
      if (item.plugin && _hasSettings(item.owner!) && !(active && editing))
        value += ' ›';
      final grouped =
          room >= 5 && query.isEmpty && item.group.startsWith('Generation · ');
      final name = grouped ? item.label.split(' (').first : item.label;
      final label = _cell(name, labelWidth);
      final line =
          '${active ? "›" : " "} $label ${clipDialogText(value, valueWidth)}';
      body.add(prefix + (active ? focus(line) : line));
    }
    if (showScopes) {
      final active = state.read(field);
      final target = _target(row!);
      final details = <String>[focus('Effective value')];
      final current = panel.effectiveModelValue?.call(field.id) ??
          _formatted(row, active.value, isDefault: active.source == null);
      details.add(clipDialogText(current, 30));
      details.add('');
      for (final scope in SettingScope.values.where(field.scopes.contains)) {
        if (row.scopes.contains(scope)) _scopeRows[details.length + 2] = scope;
        final value = state.hasOverride(field, scope)
            ? _formatted(row, state.override(field, scope))
            : 'Inherit';
        final line =
            '${active.source == scope ? '●' : ' '} ${scope.name.padRight(10)} ${clipDialogText(value, 17)}';
        details.add(scope == target ? focus(line) : line);
      }
      details.add(
          '${active.source == null ? '●' : ' '} default    ${clipDialogText(_formatted(row, field.defaultValue, isDefault: true), 17)}');
      details.add('');
      details.add('● Active · Editing ${target.name}');
      for (var i = 0; i < room; i++) {
        final padding =
            (_paneStart - visibleWidth(body[i])).clamp(0, _paneStart);
        body[i] =
            "${body[i]}${' ' * padding} │ ${i < details.length ? details[i] : ''}";
      }
    }
    final scope = row == null || row.scopes.isEmpty
        ? ''
        : panel._scopeLabel(row.scopes, _target(row));
    final search = query.isEmpty
        ? configuring == null
            ? 'Type to search all settings'
            : 'Type to filter'
        : 'Find: $query  (${rows.length})';
    final info = row == null ? '' : _detail(row);
    final description = row == null
        ? ''
        : state.applicationErrors[row.field?.id ?? row.id] ??
            (row.plugin && plugins[row.owner]?.required == true
                ? plugins[row.owner]!.blockingReasons.join(' · ')
                : row.description);
    if (_details >= 4) body.add(focus('─' * width));
    if (_details >= 1) body.add(clipDialogText(alternatives ?? info, width));
    if (_details >= 2) {
      final lines = wrapDialogWords(description, width);
      body.addAll(lines.take(_details == 4 ? 2 : 1));
    }
    final drill = row?.plugin == true && _hasSettings(row!.owner!);
    final toggle = row != null && row.toggle && _spaceToggles(row);
    final action = row == null
        ? ''
        : drill
            ? 'Enter configure'
            : toggle
                ? 'Space toggle'
                : row.open != null
                    ? 'Enter open'
                    : 'Enter edit';
    final back = query.isNotEmpty
        ? 'clear'
        : configuring != null
            ? 'back'
            : 'close';
    final hints = navigationHints(width, action: action, back: back, extra: [
      if (drill && toggle) 'Space toggle',
      if (query.isEmpty && configuring == null) '←→ category',
      if ((row?.scopes.length ?? 0) > 1) 'Tab scope',
      if (row != null) '? help',
      '↑↓ move',
      if (rows.length > room) 'PgUp/PgDn',
    ]);
    final location = configuring != null
        ? navigationTrail(['Settings', 'Plugins', _name(configuring!)], width)
        : query.isNotEmpty
            ? 'Settings · Search'
            : sidebar
                ? 'Settings · $category'
                : 'Settings · ‹ $category ›  ${categories.indexOf(category) + 1}/${categories.length}';
    final indicator = choicePosition ?? _list.position(selected, rows.length);
    var title = location;
    if (rows.length > 1 || choice != null) title += ' · $indicator';
    if (panel._notice != null) title = '${panel._notice} · $title';
    final compactScope = scope.isEmpty ? '' : '[${_target(row!).name}]';
    final scopeText = width >= visibleWidth(scope) + visibleWidth(search) + 2
        ? scope
        : compactScope;
    final header = scopeText.isEmpty
        ? search
        : '${_cell(search, (width - visibleWidth(scopeText)).clamp(1, width))}$scopeText';
    if (panel._frame.height < 6) {
      title = '${query.isNotEmpty ? "Find: $query" : location} $compactScope';
    }
    panel._show([
      state.applicationErrors.isEmpty
          ? title
          : '$title · Changes need attention',
      ...body,
      error ??
          (editing
              ? navigationHints(width,
                  action: 'Enter save',
                  back: 'cancel',
                  extra: [choice == null ? 'Ctrl-U clear' : '←→ change'])
              : hints),
    ], contextLine: header, cursor: cursor);
  }
}
