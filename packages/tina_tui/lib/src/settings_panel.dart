import 'dart:async';
import 'dart:convert';
import 'package:tina_console/tina_console.dart';
import 'package:tina_settings/tina_settings.dart';
import 'model_setting_editor.dart' show modelChoices, searchModelPicker;
import 'setting_editors.dart';
import 'settings_management.dart';

part 'settings_browser.dart';
part 'providers_panel.dart';

/// Shared scope editor plus specialized provider forms and plugin UI actions.
final class SettingsPanel {
  SettingsPanel(this.screen, this.input,
      {this.readEvent,
      this.editors = const [],
      this.effectiveModelValue,
      this.temporary = false,
      this.configure = false});
  final bool temporary;
  final String? Function(String settingId)? effectiveModelValue;

  /// Standalone setup has no workspace or conversation to write to.
  final bool configure;
  final Screen screen;

  /// The shared line input the panel reads keys from and hands the input
  /// owner back to. This is a [LineEditor], not an editor from [editors].
  final LineEditor input;
  final Future<InputEvent> Function()? readEvent;

  /// Application-contributed [ScopedSettingEditor]s that may replace a
  /// setting's built-in editor. Unrelated to [input]: these edit setting
  /// values, not console keys. Empty keeps the panel's own behavior for
  /// every setting.
  final List<ScopedSettingEditor> editors;
  late Future<InputEvent> Function() _read;
  late OverlayRegion _overlay;
  late ScreenCursor _cursor;
  void Function()? _paint;
  bool _savedSection = false;
  String? _notice;
  void _saved() {
    _savedSection = true;
    _notice = temporary ? 'Updated for this session' : 'Saved';
  }

  late SettingsManagement _management;
  late SettingsSnapshot _state;
  void repaint() => _paint?.call();
  Completer<void> _changed = Completer<void>();
  Future<InputEvent>? _pendingRead;
  Completer<void> _cancel = Completer<void>();
  bool _cancelled = false;
  SettingScope _scope = SettingScope.session;
  Set<SettingScope> _availableScopes = {...SettingScope.values};
  static const _menuWidth = 116, _menuMaxHeight = 32;
  final _breadcrumbs = <String>[];
  Rect get _frame {
    final area = dialogArea(screen.layout);
    return dialogBounds(screen.layout,
        preferredWidth: (area.width - 6).clamp(80, _menuWidth),
        preferredHeight: (area.height - 2).clamp(22, _menuMaxHeight));
  }

  int get _contentWidth => (_frame.width - 4).clamp(1, _menuWidth);
  String get _scopeLine =>
      _availableScopes.isEmpty ? '' : _scopeLabel(_availableScopes, _scope);
  String _scopeLabel(Set<SettingScope> scopes, SettingScope target) =>
      'Edit in ${[
        for (final s in SettingScope.values.where(scopes.contains))
          s == target ? '[${s.name}]' : s.name
      ].join('  ')}';
  String _title(String leaf) {
    final prefix = temporary ? 'Session only · ' : '';
    return prefix +
        navigationTrail(
            [..._breadcrumbs, leaf], _contentWidth - visibleWidth(prefix));
  }

  Future<void> _withinScopes(
      Set<SettingScope> scopes, Future<void> Function() edit) async {
    final previous = _availableScopes;
    _availableScopes = scopes;
    try {
      await edit();
    } finally {
      _availableScopes = previous;
    }
  }

  /// Release a live key reader before its session or frontend is torn down.
  void cancel() {
    _cancelled = true;
    if (!_cancel.isCompleted) _cancel.complete();
  }

  Future<InputEvent?> _nextEvent() async {
    _pendingRead ??= _read();
    final event = await Future.any<InputEvent?>(
        [_pendingRead!, _changed.future.then((_) => null)]);
    if (event != null) {
      _pendingRead = null;
      // Release the losing change listener after each key, rather than
      // accumulating one for every keystroke until a plugin changes.
      final previous = _changed;
      _changed = Completer<void>();
      previous.complete();
    }
    return event;
  }

  void _refresh() {
    _state = _management.settings.snapshot();
    final previous = _changed;
    _changed = Completer<void>();
    previous.complete();
    repaint();
  }

  /// Uses one disposable input session; closing the dialog releases that
  /// session without closing the runtime's shared settings.
  Future<bool> run(
      {required SettingsManagement management,
      String initialQuery = '',
      SettingsRegistry? sections}) async {
    _management = management;
    _state = management.settings.snapshot(refresh: true);
    _savedSection = false;
    _notice = null;
    _scope = configure ? SettingScope.global : SettingScope.session;
    _availableScopes =
        configure ? {SettingScope.global} : {...SettingScope.values};
    _cancelled = false;
    _breadcrumbs.clear();
    _cancel = Completer<void>();
    final inputSession = readEvent == null
        ? input.openInputSession(mouse: true, cancelSignal: _cancel.future)
        : null;
    _read = readEvent ?? inputSession!.read;
    _pendingRead = null;
    final unlisten = sections?.listen(_refresh);
    final stopSettings = management.listen(_refresh);
    _overlay =
        OverlayRegion(screen, const Rect(row: 0, col: 0, width: 1, height: 1));
    _cursor = screen.claimCursor();
    try {
      return await _SettingsBrowser(this, sections).run(initialQuery);
    } finally {
      try {
        unlisten?.call();
        stopSettings.call();
        management.close();
        _paint = null;
        if (!_cancel.isCompleted) _cancel.complete();
        inputSession?.dispose();
        await _pendingRead;
        _pendingRead = null;
        _overlay.hide();
        input.handleResize();
      } finally {
        _cursor.release();
      }
    }
  }

  Future<void> _manageCommandApprovals() async {
    while (true) {
      final entries = _management.commandApprovals;
      final instructions = _management.permissionInstructions;
      final selected = await _menu('Remembered permissions', [
        'Project permission instructions: '
            '${instructions == null ? '(none)' : clipDialogText(instructions, 48)}',
        for (final entry in entries)
          '${entry['scope']}${entry['decided_by'] == 'auto' ? ' (auto)' : ''}: '
              '${entry['pattern'] == null ? entry['command'] : 'regex: ${entry['pattern']}'} (${entry['directory']})',
        entries.isEmpty ? 'No remembered approvals — Back' : 'Back',
      ]);
      if (selected == null) return;
      if (selected == 0) {
        // The project's `.tina/permissions.json` instructions field:
        // what the approver reads as "User permission preferences".
        final edited = await _edit(
            'Permission instructions (project permissions.json)',
            instructions ?? '');
        if (edited == null) continue;
        _management.savePermissionInstructions(edited);
        continue;
      }
      if (selected >= entries.length + 1) return;
      final entry = entries[selected - 1];
      final revoke = await _menu('Revoke ${entry['scope']} approval?', [
        'Revoke: ${entry['pattern'] ?? entry['command']}',
        'Keep approval',
      ]);
      if (revoke == 0) _management.revokeCommandApproval(entry['id'] as String);
    }
  }

  Future<void> _openEntry(String category, Future<void> Function() open) async {
    final count = _breadcrumbs.length;
    _breadcrumbs.addAll(['Settings', category]);
    try {
      await open();
    } catch (error) {
      await _menu('Could not apply setting', [
        error is FormatException
            ? error.message.toString()
            : error is ArgumentError
                ? error.message.toString()
                : error is SettingsConflict
                    ? error.toString()
                    : error is StateError
                        ? error.message.toString()
                        : 'Check configuration and file permissions.',
        'Back',
      ]);
    } finally {
      _breadcrumbs.removeRange(count, _breadcrumbs.length);
    }
  }

  String _settingValue(SettingInfo definition, Object? value) {
    if (definition.secret)
      return value == null || value == '' ? 'unset' : '••••';
    if (value == null) return 'Inherit';
    if (value is int) return formatInteger(value);
    if (value is bool) return value ? 'On' : 'Off';
    if (value is Map &&
        definition.id == 'tina/session-controls/default_model') {
      return [value['provider'], value['model']].whereType<String>().join('/');
    }
    if (value is Map && definition.id.endsWith('/thinking')) {
      final budget = value['thinking_budget'];
      return budget == null
          ? (value['reasoning_effort'] ?? 'auto').toString()
          : '$budget tokens';
    }
    if (value is Map || value is List) return jsonEncode(value);
    return definition.choiceLabels[value.toString()] ?? value.toString();
  }

  String _settingRow(SettingInfo definition) {
    final state = _state.read(definition, scope: _scope);
    return '${definition.label}: ${_settingValue(definition, state.value)}';
  }

  Future<void> _scopedValue(SettingInfo definition,
      {bool Function()? valid, SettingsClient? client}) async {
    if (!definition.scopes.contains(_scope)) {
      _scope = SettingScope.values.firstWhere(definition.scopes.contains);
    }
    await _withinScopes(definition.scopes,
        () => _contributedValue(definition, valid: valid, client: client));
  }

  /// Contributed editors run before the built-in editors: the first one that
  /// handles the definition owns the edit and returns a value; the panel
  /// alone writes it through the scoped-settings path. Without a contributor
  /// the built-in editors run unchanged.
  Future<void> _contributedValue(SettingInfo definition,
      {bool Function()? valid, SettingsClient? client}) async {
    final editor = editors.where((e) => e.handles(definition)).firstOrNull;
    if (editor == null) {
      await _editScopedValue(definition, valid: valid, client: client);
      return;
    }
    if (valid?.call() == false) return;
    final connection = client ?? _management.settings;
    final snapshot = connection.snapshot(refresh: true);
    final scope = _scope;
    final value = await editor.edit(ScopedSettingEdit(
        definition: definition,
        value: snapshot.read(definition, scope: scope).value.toString(),
        scope: scope,
        providers: _management.providers,
        openDraft: () => _management.openDraft(scope),
        closeDraft: _management.closeDraft,
        editText: (label, initial) => _edit(label, initial, valid: valid),
        screen: screen,
        title: _title,
        bounds: () => _frame,
        contextLine: () => _scopeLine,
        readEvent: _formEvent,
        hideOverlay: _overlay.hide,
        setRepaint: (paint) => _paint = paint));
    if (value == null) return;
    if (valid?.call() == false) return;
    connection.update(scope,
        expectedRevision: snapshot.revision, values: {definition.id: value});
    _refresh();
    _saved();
  }

  Future<void> _editScopedValue(SettingInfo definition,
      {bool Function()? valid,
      SettingsClient? client,
      _SettingsBrowser? browser}) async {
    if (valid?.call() == false) return;
    final connection = client ?? _management.settings;
    final snapshot = connection.snapshot(refresh: true);
    final scope = _scope;
    final current = snapshot.read(definition, scope: scope).value;
    final Object? value;
    if (definition.kind == SettingKind.toggle) {
      value = current != true;
    } else if (definition.kind == SettingKind.choice) {
      final options = definition.choices;
      final selected = browser != null
          ? await browser.choose(definition, current)
          : await _menu(
              definition.label,
              [
                for (final option in options)
                  definition.choiceLabels[option] ?? option
              ],
              valid: valid,
              showDescription: true,
              descriptionFor: (_) => definition.description,
              initialSelected: options
                  .indexOf(current.toString())
                  .clamp(0, options.length - 1));
      if (selected == null) return;
      value = options[selected];
    } else {
      final text = await _edit(
          definition.label,
          definition.secret
              ? ''
              : definition.kind == SettingKind.object
                  ? jsonEncode(current)
                  : current.toString(),
          numeric: definition.kind == SettingKind.integer,
          inline: browser == null
              ? null
              : (input, error) => browser.paint(input: input, error: error),
          secret: definition.secret,
          valid: valid);
      if (text == null) return;
      value = definition.kind == SettingKind.integer
          ? int.tryParse(text.replaceAll(',', ''))
          : definition.kind == SettingKind.object
              ? jsonDecode(text)
              : text;
    }
    if (valid?.call() == false) return;
    connection.update(scope,
        expectedRevision: snapshot.revision, values: {definition.id: value});
    _refresh();
    _saved();
  }

  String _definitionHelp(SettingInfo definition) =>
      '${definition.description}\n${[
        for (final scope in SettingScope.values)
          '${scope.name}: ${_settingValue(definition, _state.override(definition, scope))}',
        'Default: ${_settingValue(definition, definition.defaultValue)}',
        'Effective here: ${_settingValue(definition, _state.read(definition).value)} (${_state.read(definition).sourceLabel})',
        'Applies: ${_applyLabel(definition.applyAt)}',
        if (_state.applicationErrors[definition.id] != null)
          _state.applicationErrors[definition.id]!,
      ].join('\n')}';

  String _applyLabel(ApplyAt timing) => switch (timing) {
        ApplyAt.immediately => 'immediately',
        ApplyAt.nextRequest => 'next request',
        ApplyAt.whenIdle => 'when idle',
        ApplyAt.newSession => 'new conversations',
        ApplyAt.restart => 'after restart',
      };
  Future<void> _scopedPlugins() async {
    final fields = _state.catalog.definitions
        .where(
            (d) => d.id.endsWith('/enabled') && d.configPath.first == 'plugins')
        .toList()
      ..sort((a, b) => a.owner.compareTo(b.owner));
    final delivery = _state.catalog['tina/approvals/channel'];
    var pluginInfo = _management.plugins;
    var query = '';
    var selected = 0;
    var column = _scope.index;
    while (true) {
      var reset = false;
      var about = false;
      List<String> items() {
        pluginInfo = _management.plugins;
        return [
          _settingRow(delivery),
          for (final field in fields)
            '[${pluginInfo[field.owner]?.required == true || _state.read(field, scope: _scope).value == true ? '✓' : ' '}] ${field.owner}'
        ];
      }

      final choice = await _menu('Plugins · ✓ on in this scope', items(),
          itemsNow: items,
          checkboxes: true,
          contextLine: _pluginColumnsHeader,
          onHorizontal: (delta) {
            column = (column + delta) % 4;
            if (column < 3) _scope = SettingScope.values[column];
          },
          rowFor: (i) => i == 0
              ? _settingRow(delivery)
              : _pluginColumnsRow(
                  '${fields[i - 1].owner}${pluginInfo[fields[i - 1].owner]?.required == true ? ' · required' : ''}',
                  [
                    for (final scope in SettingScope.values)
                      _state.read(fields[i - 1], scope: scope).value == true,
                  ],
                  column),
          showDescription: true,
          initialSelected: selected,
          initialQuery: query,
          onQuery: (value) => query = value,
          onReset: () => reset = true,
          onAbout: () => about = true,
          descriptionFor: (i) => i == 0
              ? delivery.description
              : pluginInfo[fields[i - 1].owner]?.description ??
                  fields[i - 1].description,
          detailFor: (i) => i == 0
              ? 'Where permission prompts appear · applies to new conversations'
              : pluginInfo[fields[i - 1].owner]?.required == true
                  ? pluginInfo[fields[i - 1].owner]!.blockingReasons.join('; ')
                  : '${column == 3 ? 'All: toggle session, workspace and global' : '${_scope.name}: ${_state.hasOverride(fields[i - 1], _scope) ? 'set here' : 'inherited from ${_state.read(fields[i - 1], scope: _scope).sourceLabel}'}'} · ${pluginInfo[fields[i - 1].owner]?.status ?? _applyLabel(fields[i - 1].applyAt)}');
      if (choice == null) return;
      selected = choice;
      if (about) {
        final id = choice == 0 ? delivery.owner : fields[choice - 1].owner;
        final blurb = choice == 0
            ? delivery.description
            : pluginInfo[id]?.description ?? fields[choice - 1].description;
        await _help('About $id', [blurb]);
        continue;
      }
      if (choice == 0) {
        await _scopedValue(delivery);
        continue;
      }
      final field = fields[choice - 1];
      await _changePlugin(field, pluginInfo[field.owner],
          reset: reset, all: column == 3);
    }
  }

  Future<void> _changePlugin(SettingInfo field, PluginSettingInfo? info,
      {required bool reset, bool all = false}) async {
    final required = info?.required == true;
    // A dependency requires the plugin in the effective conversation, not
    // necessarily in every scope. Allow promotion to missing scopes.
    if (required &&
        (reset ||
            (all
                ? SettingScope.values.every(
                    (scope) => _state.read(field, scope: scope).value == true)
                : _state.read(field, scope: _scope).value == true))) return;
    if (reset) {
      if (all) {
        _management.settings
            .setInAllScopes(field.id, null, expectedRevision: _state.revision);
      } else {
        _management.settings.update(_scope,
            expectedRevision: _state.revision, remove: {field.id});
      }
      _refresh();
      _saved();
      return;
    }
    // Enabling a plugin with unselected dependencies cascades them on;
    // disabling one with live consumers cascades them off. Both ask once,
    // then commit as one revision-checked write.
    final effective = _state.read(field, scope: _scope).value == true;
    final enabling = required ||
        !effective ||
        (all &&
            !SettingScope.values
                .every((scope) => _state.override(field, scope) == true));
    final also = (enabling
            ? info?.missingDependencies ?? const <String>[]
            : info?.dependents ?? const <String>[])
        .where((other) => other != field.owner)
        .toList();
    if (!await _confirmCascade(field.owner, enabling, also)) return;
    try {
      if (all) {
        // One action across the three layers; dependencies/providers ride
        // along so every intermediate selection stays valid.
        for (final target in [
          if (enabling) ...(info?.missingDependencies ?? const []).reversed,
          field.owner,
          if (!enabling) ...?info?.dependents,
        ]) {
          _management.settings.setInAllScopes('$target/enabled', enabling,
              expectedRevision: _state.revision);
          _refresh();
        }
      } else {
        _management.settings
            .update(_scope, expectedRevision: _state.revision, values: {
          field.id: enabling,
          for (final other in also) '$other/enabled': enabling,
        });
      }
      _refresh();
      _saved();
    } catch (error) {
      await _menu('Could not change plugin', ['$error', 'Back']);
    }
  }

  /// Ask before a toggle cascades to other plugins. Returns true to proceed.
  Future<bool> _confirmCascade(
      String owner, bool enabling, List<String> also) async {
    if (also.isEmpty) return true;
    final lines = [
      if (enabling) 'Requires enabling:' else 'Also disables:',
      for (final other in also) '  $other',
      'Continue? · Back',
    ];
    final choice = await _menu(
        '${enabling ? 'Enable' : 'Disable'} $owner${also.length > 1 ? ' +${also.length - 1}' : ''}',
        lines,
        initialSelected: lines.length - 1);
    return choice == lines.length - 1;
  }

  Future<void> _generation(ProviderDraft document,
      {String? provider,
      bool focusThinking = false,
      bool staged = false}) async {
    final form = _management.generation(document, provider: provider);
    if (form.members.isNotEmpty) {
      final choice = await _menu('Generation for pool member', form.members);
      if (choice != null)
        await _generation(document,
            provider: form.members[choice],
            focusThinking: focusThinking,
            staged: staged);
      return;
    }
    if (!form.exists) {
      await _menu('Choose and save your provider and model first', ['Back']);
      return;
    }
    final id = form.provider;
    final automaticOutput = form.automaticOutput;
    var output = TextLineInput(buffer: form.output, cursor: form.output.length);
    var replaceOutput = true;
    final budget = form.budget;
    final efforts = form.efforts;
    final labels = [
      for (var i = 0; i < efforts.length; i++)
        efforts[i] == 'budget'
            ? 'Custom (${formatInteger(budget!)} tokens)'
            : form.labels[i]
    ];
    var thinking = form.selected;
    var selected = focusThinking ? 1 : 0;
    String? error;
    bool dirty() => output.buffer != form.output || thinking != form.selected;
    void paint() {
      final prefix = '${selected == 0 ? '›' : ' '} Output limit: ';
      final view = textFieldView(output,
          numeric: true,
          width: (_contentWidth - visibleWidth(prefix)).clamp(1, 10000));
      _show([
        '${dirty() ? 'Unsaved · ' : ''}Generation · $id',
        '$prefix${output.buffer.isEmpty ? automaticOutput == null ? 'Automatic (the server default)' : 'Automatic (${formatInteger(automaticOutput)})' : view.text}',
        '${selected == 1 ? '›' : ' '} Thinking: ${labels[thinking]}',
        error ??
            navigationHints(_contentWidth,
                action: staged ? 'Enter confirm' : 'F2 save',
                back: 'cancel',
                extra: [
                  '↑↓ select',
                  '←→ edit',
                  'Ctrl-U Automatic',
                  if (!staged) 'Ctrl-S save'
                ]),
      ],
          cursor: selected == 0
              ? (
                  1,
                  visibleWidth(prefix) +
                      (output.buffer.isEmpty ? 0 : view.cursorColumn)
                )
              : null);
    }

    while (!_cancelled) {
      _paint = paint;
      repaint();
      final event = await _nextEvent();
      if (event == null) continue;
      error = null;
      switch (event) {
        case EscapeKey():
        case ControlKey(code: ControlCode.ctrlC):
          if (!dirty() || await _discardDraft()) return;
        case MouseEvent(action: MouseAction.press):
          final bounds = _frame;
          final hit = event.row - bounds.row - (bounds.height >= 6 ? 2 : 1);
          if (bounds.containsCell(event.row, event.col) &&
              (hit == 0 || hit == 1)) {
            selected = hit;
            replaceOutput = true;
          }
        case ArrowKey(direction: ArrowDirection.up):
        case ArrowKey(direction: ArrowDirection.down):
        case ControlKey(code: ControlCode.tab):
          selected = 1 - selected;
          replaceOutput = true;
        case ArrowKey(direction: ArrowDirection.left) when selected == 1:
          if (selected == 1) thinking = (thinking - 1) % labels.length;
        case ArrowKey(direction: ArrowDirection.right) when selected == 1:
        case CharInput(text: ' ') when selected == 1:
          if (selected == 1) thinking = (thinking + 1) % labels.length;
        case CharInput(:final text):
        case PasteInput(:final text):
          if (selected == 0) {
            final digits = _numericText(text);
            if (digits == null) {
              error = 'Type a number, or Ctrl-U for Automatic.';
            } else {
              output = (replaceOutput ? const TextLineInput() : output)
                  .insert(digits);
              replaceOutput = false;
            }
          }
        case ControlKey(code: ControlCode.enter) when !staged:
          selected = 1 - selected;
          replaceOutput = true;
        case FunctionKey(code: FunctionKeyCode.f2):
        case ControlKey(code: ControlCode.ctrlS):
        case ControlKey(code: ControlCode.enter):
          final number =
              output.buffer.isEmpty ? null : int.tryParse(output.buffer);
          if (output.buffer.isNotEmpty && (number == null || number <= 0)) {
            error = 'Output limit must be a positive number.';
            continue;
          }
          final fields = <String, dynamic>{
            if (number != null) 'max_output': number,
            if (efforts[thinking] == 'budget')
              'thinking_budget': budget
            else
              'reasoning_effort': efforts[thinking],
          };
          try {
            if (staged) {
              final providerFields = document.table('providers')[id] as Map;
              for (final key in [
                'max_output',
                'reasoning_effort',
                'thinking_budget'
              ]) {
                providerFields.remove(key);
              }
              providerFields.addAll(fields);
              return;
            }
            _management.saveGeneration(document, id, fields);
            _refresh();
            _saved();
            return;
          } catch (failure) {
            error = failure is SettingsConflict
                ? failure.toString()
                : failure is FormatException
                    ? 'These choices are incompatible. Try Automatic thinking.'
                    : 'Could not save; check permissions or reopen Settings.';
          }
        default:
          if (selected == 0) {
            final edited = _editKey(output, event);
            if (edited != null) {
              output = edited;
              replaceOutput = false;
            }
          }
      }
    }
  }

  /// Opens the profile table over the GLOBAL config draft: the table
  /// edits `[profiles]` in the config file on disk (what a restart and
  /// every checkout reads) — never a session-scoped override, which is
  /// what the old leg-rows editor wrote and why its edits did not
  /// persist.
  Future<void> _openProfileTable() async {
    final draft =
        _management.openDraft(SettingScope.global, providerCatalog: true);
    try {
      await _presets(draft);
    } finally {
      _management.closeDraft(draft);
    }
  }

  /// The config's profile presets, as a four-column table — name, main,
  /// subagent, approver — one row per profile (the synthesized
  /// `default` from the legacy `model`/`provider` keys included when
  /// the config declares no `[profiles]` table). Enter on a model cell
  /// opens the searchable model picker and writes the leg; Enter on
  /// the name cell edits it in place (a duplicate name is refused with
  /// an inline error; the synthesized `default` counts as taken); `x`
  /// clears a leg back to its fallback; `a` adds a profile, `d`
  /// deletes the selected one and `s` sets the active profile. Ctrl-S/F2 saves
  /// the draft. Escape leaves the file unchanged.
  Future<void> _presets(ProviderDraft draft) async {
    const legs = ['main', 'subagent', 'approver'];
    const fallbacks = {
      'main': 'inherits default',
      'subagent': 'inherits main',
      'approver': 'inherits main',
    };
    var row = 0;
    var column = 1; // 0 = name, 1..3 = legs
    var renaming = false;
    TextLineInput nameInput = const TextLineInput();
    String? error;
    final table = draft.table('profiles');

    bool synthesized(String rawName) => table.isEmpty && rawName == 'default';
    String displayName(String rawName) => rawName.isEmpty ? 'default' : rawName;
    String rawFor(String rawName) => rawName.isEmpty ? 'default' : rawName;

    // The legacy default lines, shown as the synthesized row's main.
    String legacyDefault() {
      final defaults = draft.table('default');
      final provider = defaults['provider'] as String? ?? '';
      final model = defaults['model'] as String? ?? '';
      if (model.isEmpty) return '';
      return provider.isEmpty ? model : '$provider/$model';
    }

    final list = DialogList();
    var showDetails = false;
    int nameEnd = 0, columnWidth = 0;
    bool compact = false;
    final choices =
        modelChoices(draft, _management.providers, '')?.refs.toSet() ?? {};
    String resolved(String name, String leg) {
      final raw = _presetLegValue(draft, name, leg) ??
          _presetLegValue(draft, name, 'main') ??
          legacyDefault();
      if (raw.isEmpty || raw.contains('/')) return raw;
      return "${draft.table('default')['provider'] ?? 'anthropic'}/$raw";
    }

    String cellFor(String name, String leg, {bool detail = false}) {
      final actual = resolved(name, leg);
      final inherited = _presetLegValue(draft, name, leg) == null &&
          !(synthesized(name) && leg == 'main');
      final warning = actual.isNotEmpty && !choices.contains(actual);
      final label = inherited
          ? '${fallbacks[leg]}${detail && actual.isNotEmpty ? ' · $actual' : ''}'
          : actual;
      return warning
          ? '${detail ? 'Unlisted or disabled · ' : '! '}$label'
          : label;
    }

    List<String> takenNames() =>
        table.keys.map(displayName).where((n) => n.isNotEmpty).toList();

    String clipCell(String text, int columns) {
      final clipped = clipDialogText(text, columns);
      return '$clipped${' ' * (columns - visibleWidth(clipped)).clamp(0, columns)}';
    }

    String rowCell(String text, int columns, bool focused) =>
        focused ? clipCell('[$text]', columns) : clipCell(text, columns);

    void paint() {
      final names =
          table.isEmpty ? ['default'] : table.keys.cast<String>().toList()
            ..sort();
      final active = draft.values['profile'] as String? ?? 'default';
      final width = _contentWidth;
      final nameWidth = (width >= 72
              ? 16
              : width >= 52
                  ? 12
                  : 8)
          .clamp(4, width);
      final legWidth = ((width - nameWidth - 5) / 3).floor().clamp(4, width);
      final available =
          (_frame.height - (_frame.height >= 6 ? 5 : 4)).clamp(1, 40);
      final top = _frame.height >= 6 ? 2 : 1;
      String status() =>
          '${draft.hasChanges ? 'Unsaved · ' : ''}Model presets · Global · ${compact ? '${row + 1}/${names.length}' : list.position(row, names.length)}';
      final hints = navigationHints(width,
          action: renaming ? 'Enter accept name' : 'Enter edit',
          back: renaming ? 'cancel' : 'back',
          extra: renaming
              ? []
              : [
                  width >= 54 ? 'Ctrl-S/F2 save' : 'F2 save',
                  '? keys',
                  '↑↓ profile',
                  '←→ field'
                ]);
      const actions = 'a add · c copy · s active · x clear · d delete';
      compact = showDetails || width < 72 || available < 3;
      if (compact) {
        final name = names[row];
        final view = renaming
            ? textFieldView(nameInput, width: (width - 12).clamp(1, width))
            : null;
        final labels = ['Name', 'Main', 'Subagent', 'Approver'];
        final slots = available.clamp(1, 4);
        list.begin(_frame, slots);
        final first = list.first(column, 4);
        final lines = <String>[];
        for (var i = first; i < first + slots; i++) {
          list.mark(top + i - first, i);
          final value = i == 0
              ? (view?.text ?? displayName(name))
              : cellFor(name, legs[i - 1], detail: true);
          final line =
              '${column == i ? '›' : ' '} ${labels[i].padRight(9)} $value';
          lines.add(column == i
              ? screen.colorize(screen.theme.border.focus, line)
              : line);
        }
        _show([
          status(),
          ...lines,
          if (available >= 5)
            '↑↓ profile · ←→ field${width >= 72 ? ' · Tab table' : ''}',
          if (available >= 6 && width >= actions.length) actions,
          error ?? hints
        ],
            contextLine:
                '${active == name ? '★ ' : ''}${displayName(name)} · Global',
            cursor: view == null ? null : (1, 11 + view.cursorColumn));
        return;
      }
      nameEnd = 4 + nameWidth;
      columnWidth = legWidth + 1;
      final showActions = available >= 4;
      final bodyHeight = available - (showActions ? 3 : 2);
      list.begin(_frame, bodyHeight);
      final first = list.first(row, names.length);
      for (var i = first; i < first + bodyHeight && i < names.length; i++) {
        list.mark(top + 1 + i - first, i);
      }
      final lines = <String>[
        '   NAME'.padRight(nameWidth + 5) +
            'MAIN'.padRight(legWidth + 2) +
            'SUBAGENT'.padRight(legWidth + 2) +
            'APPROVER',
        for (var i = first; i < names.length && i < first + bodyHeight; i++)
          () {
            final rawName = names[i];
            final selectedRow = i == row;
            final name = displayName(rawName);
            final activeMark = name == active ? '*' : ' ';
            final focusMark = selectedRow ? '>' : ' ';
            final nameText = selectedRow && renaming
                ? textFieldView(nameInput, width: nameWidth - 2).text
                : name;
            return '$focusMark$activeMark '
                '${rowCell(nameText, nameWidth, selectedRow && column == 0)} '
                '${rowCell(cellFor(rawName, legs[0]), legWidth, selectedRow && column == 1)} '
                '${rowCell(cellFor(rawName, legs[1]), legWidth, selectedRow && column == 2)} '
                '${rowCell(cellFor(rawName, legs[2]), legWidth, selectedRow && column == 3)}';
          }(),
      ];
      final view =
          renaming ? textFieldView(nameInput, width: nameWidth - 2) : null;
      _show([
        status(),
        ...lines,
        column == 0
            ? 'Enter rename · c duplicate'
            : '${legs[column - 1]} · ${cellFor(names[row], legs[column - 1], detail: true)}',
        if (showActions) '$actions · Tab details',
        error ?? hints
      ],
          cursor:
              view == null ? null : (2 + (row - first), 4 + view.cursorColumn));
    }

    while (!_cancelled) {
      final names =
          table.isEmpty ? ['default'] : table.keys.cast<String>().toList()
            ..sort();
      row = row.clamp(0, names.length - 1);
      column = column.clamp(0, 3);
      _paint = paint;
      repaint();
      final event = await _nextEvent();
      if (event == null || _cancelled) continue;
      // An inline error lasts until the next key (the repaint above
      // is what shows it); the handlers may set a fresh one.
      error = null;

      if (renaming) {
        switch (event) {
          case EscapeKey():
          case ControlKey(code: ControlCode.ctrlC):
            renaming = false;
          case ControlKey(code: ControlCode.enter):
            final text = nameInput.buffer.trim();
            final rawName = names[row];
            final current = displayName(rawName);
            if (text.isEmpty) {
              error = 'A profile name must not be empty.';
            } else if (text == current) {
              renaming = false; // rename to itself: a no-op success
            } else if (takenNames().contains(text) || text == 'default') {
              // 'default' is always taken: authored, or the
              // synthesized row every config carries.
              error = 'A profile named "$text" already exists.';
            } else {
              // Rename in place: the legs carry over untouched. The
              // synthesized row materializes with the legacy default
              // it displayed as its main leg.
              final carried = table[rawFor(rawName)] ??
                  (synthesized(rawName) && legacyDefault().isNotEmpty
                      ? <String, dynamic>{'main': legacyDefault()}
                      : <String, dynamic>{});
              table[text] = carried;
              table.remove(rawFor(rawName));
              row = (table.keys.toList()..sort()).indexOf(text);
              if ((draft.values['profile'] ?? 'default') == current) {
                draft.values['profile'] = text;
              }
              renaming = false;
            }
          case CharInput(:final text):
          case PasteInput(:final text):
            nameInput =
                nameInput.insert(text.replaceAll(RegExp(r'[\r\n]'), ''));
          default:
            nameInput = _editKey(nameInput, event) ?? nameInput;
        }
        continue;
      }

      switch (event) {
        case EscapeKey():
        case ControlKey(code: ControlCode.ctrlC):
          if (!draft.hasChanges || await _discardDraft()) return;
        case FunctionKey(code: FunctionKeyCode.f2):
        case ControlKey(code: ControlCode.ctrlS):
          if (!draft.hasChanges) return;
          try {
            _management.saveDraft(draft);
            _saved();
            return;
          } on FormatException catch (failure) {
            error = failure.message;
          }
        case ControlKey(code: ControlCode.tab || ControlCode.backtab):
          showDetails = !showDetails;
        case ScrollEvent():
        case EditingKey(action: EditingAction.home || EditingAction.end):
          row = list.move(event, row, names.length)!;
        case MouseEvent():
          final index = list.hit(event);
          if (index == null) continue;
          if (compact) {
            column = index;
          } else {
            row = index;
            final x = event.col - _frame.col - 2;
            column = x < nameEnd
                ? 0
                : (1 + (x - nameEnd) ~/ columnWidth).clamp(1, 3);
          }
        case ArrowKey(:final direction):
          switch (direction) {
            case ArrowDirection.up:
            case ArrowDirection.pageUp:
            case ArrowDirection.down:
            case ArrowDirection.pageDown:
              row = list.move(event, row, names.length)!;
            case ArrowDirection.left:
              column = (column - 1).clamp(0, 3);
            case ArrowDirection.right:
              column = (column + 1).clamp(0, 3);
          }
        case ControlKey(code: ControlCode.enter):
          if (column == 0) {
            // Enter on the name cell: edit the name in place.
            renaming = true;
            final current = displayName(names[row]);
            nameInput = TextLineInput(buffer: current, cursor: current.length);
          } else {
            final rawName = names[row];
            final leg = legs[column - 1];
            final picked = await _pickPresetModel(
                draft,
                displayName(rawName),
                leg,
                _presetLegValue(draft, rawFor(rawName), leg) ??
                    (synthesized(rawName) && leg == 'main'
                        ? legacyDefault()
                        : ''));
            if (picked != null && picked.trim().isNotEmpty) {
              _preset(draft, rawFor(rawName))[leg] = picked.trim();
            }
          }
        case CharInput(:final text):
          switch (text.toLowerCase()) {
            case '?':
              await _help('Profile keys', [
                '↑↓  Select profile',
                '←→  Select field',
                'Enter  Rename or edit model',
                'a  Add profile',
                'c  Duplicate profile',
                's  Make active',
                'x  Clear model override',
                'd  Delete profile',
                if (_contentWidth >= 72) 'Tab  Switch table and details',
                'Ctrl-S/F2  Save changes',
                'Esc  Back',
              ]);
            case 'a':
            case 'c':
              final duplicate = text.toLowerCase() == 'c';
              final source = names[row];
              final entered = await _edit(
                  duplicate ? 'Duplicate $source as' : 'New profile name', '');
              final name = entered?.trim() ?? '';
              if (name.isEmpty) break;
              if (takenNames().contains(name) || name == 'default') {
                error = 'A profile named "$name" already exists.';
                break;
              }
              if (duplicate) {
                final original = table[source] ??
                    <String, dynamic>{
                      if (legacyDefault().isNotEmpty) 'main': legacyDefault()
                    };
                table[name] = jsonDecode(jsonEncode(original));
              } else {
                _preset(draft, name);
              }
              row = (table.keys.toList()..sort()).indexOf(name);
              column = 1;
            case 'd':
              final rawName = names[row];
              if (synthesized(rawName) || table.isEmpty) break;
              final confirmed = await _menu(
                  'Delete profile ${displayName(rawName)}?',
                  ['Delete', 'Keep']);
              if (confirmed == 0) {
                table.remove(rawFor(rawName));
                if ((draft.values['profile'] as String?) ==
                    displayName(rawName)) {
                  draft.values.remove('profile');
                }
                row = row.clamp(0, names.length > 1 ? names.length - 2 : 0);
              }
            case 'x':
              if (column > 0) {
                final rawName = names[row];
                if (!synthesized(rawName)) {
                  final profile = _preset(draft, rawFor(rawName));
                  profile.remove(legs[column - 1]);
                  if (column == 3) profile.remove('judge');
                }
              }
            case 's':
              if (names.isNotEmpty) {
                draft.values['profile'] = displayName(names[row]);
              }
            default:
              break;
          }
        default:
          break;
      }
    }
  }

  /// The searchable model picker for one profile leg, over the same
  /// draft the table edits (the picker's list reflects the in-progress
  /// provider configuration). Falls back to the text editor when no
  /// provider offers models.
  Future<String?> _pickPresetModel(
      ProviderDraft draft, String name, String leg, String current) async {
    final choices = modelChoices(draft, _management.providers, current);
    if (choices == null) {
      return _edit('$name · $leg', current, suggestions: [
        for (final provider in _management.providers)
          for (final model in provider.models.keys) '${provider.id}/$model',
      ]);
    }
    return searchModelPicker(
        screen: screen,
        title: _title('Profile $name · $leg'),
        choices: choices,
        bounds: () => _frame,
        contextLine: () => _scopeLine,
        readEvent: _formEvent,
        hideOverlay: _overlay.hide,
        setRepaint: (paint) => _paint = paint);
  }

  Map<String, dynamic> _preset(ProviderDraft draft, String name) {
    final table = draft.table('profiles');
    final existing = table[name];
    if (existing is Map) return existing as Map<String, dynamic>;
    // A one-line profile (a bare main value) becomes its table on the
    // first write; nothing is materialized by a read.
    final created = <String, dynamic>{
      if (existing is String && existing.isNotEmpty) 'main': existing,
    };
    table[name] = created;
    return created;
  }

  String? _presetLegValue(ProviderDraft draft, String name, String leg) {
    String? legValue(Object? value) => switch (value) {
          null => null,
          String text => text.isEmpty ? null : text,
          // The `{provider = ..., model = ...}` table spelling of one
          // leg; an empty model means the leg is unset.
          Map legTable =>
            (legTable['model'] == null || '${legTable['model']}'.isEmpty)
                ? null
                : (legTable['provider'] == null || legTable['provider'] == ''
                    ? '${legTable['model']}'
                    : '${legTable['provider']}/${legTable['model']}'),
          final other => other.toString(),
        };
    return switch (draft.table('profiles')[name]) {
      null => null,
      // A one-line profile is its main leg.
      String oneLine => leg == 'main' ? legValue(oneLine) : null,
      Map profile =>
        legValue(profile[leg] ?? (leg == 'approver' ? profile['judge'] : null)),
      final other => other.toString(),
    };
  }

  /// One level of controls inside a settings section: rows, space toggles,
  /// Enter-to-edit. A [SettingGroup] row opens this same list one level
  /// deeper over the group's controls, so sections can collapse many fields
  /// for one object into a single row (Enter for details).
  Future<void> _controlList(List<SettingControl> Function() controls,
      {required String title,
      required bool Function() valid,
      String initialQuery = ''}) async {
    var selected = 0;
    var query = initialQuery;
    while (valid()) {
      List<SettingControl> current() {
        final built = valid() ? controls() : <SettingControl>[];
        if (built.map((c) => c.id).toSet().length != built.length) {
          throw StateError('duplicate control ID in $title');
        }
        return built;
      }

      List<String> items() {
        final built = current();
        return [
          for (final control in built)
            switch (control) {
              SettingGroup() => '${control.label}: ${control.value()}',
              SettingToggle() =>
                '${control.label}: ${control.read() ? 'On' : 'Off'}',
              SettingText() =>
                '${control.label}: ${control.secret ? '••••' : control.read()}',
              SettingChoice() => '${control.label}: ${control.read()}',
              SettingAction() => control.label,
              ScopedSettingControl() =>
                '${control.definition.label}: ${_settingValue(control.definition, control.settings.snapshot().read(control.definition, scope: _scope).value)}',
            }
        ];
      }

      final chosenIndex = await _menu(title, items(),
          itemsNow: items,
          valid: valid,
          keysNow: () => current().map((c) => c.id).toList(),
          initialSelected: selected,
          initialQuery: query,
          onSelected: (index) => selected = index,
          onQuery: (value) => query = value,
          canToggle: (i) =>
              current()[i] is SettingToggle ||
              current()[i] is ScopedSettingControl &&
                  (current()[i] as ScopedSettingControl).definition.kind ==
                      SettingKind.toggle);
      if (chosenIndex == null || !valid()) return;
      final built = current();
      if (chosenIndex >= built.length) return;
      final control = built[chosenIndex];
      _breadcrumbs.add(title);
      try {
        await _openControl(control, controls, valid);
      } finally {
        _breadcrumbs.removeLast();
      }
    }
  }

  Future<void> _openControl(SettingControl control,
      List<SettingControl> Function() controls, bool Function() valid) async {
    if (control is SettingGroup) {
      await _controlList(control.controls, title: control.label, valid: valid);
      return;
    }
    final scopes = control.scopes;
    if (scopes != null && scopes.isNotEmpty && !scopes.contains(_scope)) {
      _scope = SettingScope.values.firstWhere(scopes.contains);
    }
    // Unloading while an editor is open invalidates its callback.
    bool available() => valid() && controls().any((c) => c.id == control.id);
    try {
      await _withinScopes(control.scopes ?? _availableScopes, () async {
        switch (control) {
          case SettingGroup():
            break;
          case SettingToggle():
            if (available()) await control.change(!control.read());
          case SettingText():
            final value = await _edit(control.label, control.read(),
                secret: control.secret, valid: available);
            if (value != null && available()) await control.change(value);
          case SettingChoice():
            final index =
                await _menu(control.label, control.options, valid: available);
            if (index != null && available())
              await control.change(control.options[index]);
          case SettingAction():
            if (available()) await control.invoke();
          case ScopedSettingControl():
            if (available())
              await _scopedValue(control.definition,
                  valid: available, client: control.settings);
        }
      });
    } catch (_) {
      if (valid())
        await _menu('Could not apply setting', ['Back'], valid: valid);
    }
  }

  Future<void> _section(
      SettingsRegistry registry, SettingsSection section) async {
    await _controlList(() => section.build(),
        title: section.title, valid: () => registry.contains(section));
  }

  Future<InputEvent> _formEvent() async {
    while (!_cancelled) {
      final event = await _nextEvent();
      if (event != null) return event;
    }
    return EscapeKey();
  }

  Future<bool> _defaultModel(
      ProviderDraft document, List<ProviderOption> descriptors) async {
    final defaults = document.table('default');
    final current =
        '${defaults['provider'] as String? ?? 'anthropic'}/${defaults['model'] as String? ?? ''}';
    final choices = modelChoices(document, descriptors, current);
    final chosen = choices == null
        ? null
        : await searchModelPicker(
            screen: screen,
            title: _title('Choose default model'),
            choices: choices,
            bounds: () => _frame,
            contextLine: () => _scopeLine,
            readEvent: _formEvent,
            hideOverlay: _overlay.hide,
            setRepaint: (paint) => _paint = paint);
    if (chosen != null) {
      final slash = chosen.indexOf('/');
      defaults['provider'] = chosen.substring(0, slash);
      defaults['model'] = chosen.substring(slash + 1);
    }
    return chosen != null;
  }

  Future<void> _editCredential(
      ProviderDraft draft, String id, String field) async {
    final label = field == 'api_key' ? 'API key' : 'Auth token';
    final value =
        await _edit('Replace $label · blank keeps current', '', secret: true);
    if (value != null && value.trim().isNotEmpty) {
      draft.editSecret(id, field, SecretEdit.replace(value.trim()));
    }
  }

  Future<void> _editEndpoint(Map<String, dynamic> fields) async {
    final old = fields['base_url'] as String? ?? '';
    final next = await _edit('Base URL · blank uses default', old,
        validate: (text) => text.isEmpty || validProviderEndpoint(text.trim())
            ? null
            : 'Use http(s)://host/path without credentials, query or fragment');
    if (next == null) return;
    if (next.isEmpty) {
      fields.remove('base_url');
    } else {
      fields['base_url'] = next.trim();
    }
  }

  Future<bool> _discardDraft() async {
    if (_cancelled) return true;
    return await _menu(
            'Discard unsaved changes?', ['Keep editing', 'Discard changes']) ==
        1;
  }

  Future<bool> _providers(
          ProviderDraft document, List<ProviderOption> descriptors,
          {String? provider, String? model}) =>
      _ProviderEditor(this, document, descriptors, provider, model).run();

  Future<void> _providerFields(ProviderDraft document,
      List<ProviderOption> descriptors, String id) async {
    final providers = document.table('providers');
    final ids = {...descriptors.map((d) => d.id), ...providers.keys}.toList();
    final values = providers.putIfAbsent(id, () => <String, dynamic>{})
        as Map<String, dynamic>;
    final builtin = descriptors.where((d) => d.id == id).firstOrNull;
    while (true) {
      const fields = [
        'name',
        'wire',
        'base_url',
        'api_key',
        'auth_token',
        'models',
        'disabled_models',
        'members',
        'requests_per_minute',
        'min_request_interval_ms',
        'generation',
        'output_token_field'
      ];
      const labels = [
        'Display name',
        'Wire',
        'Base URL',
        'API key',
        'Auth token',
        'Models (id|label)',
        'Disabled models',
        'Pool members (provider or provider/model)',
        'Requests per minute',
        'Request spacing (ms)',
        'Generation settings',
        'Output token field'
      ];
      final choice = await _menu(
          '${document.hasChanges ? 'Unsaved · ' : ''}Provider: $id', [
        for (var i = 0; i < fields.length; i++)
          fields[i] == 'generation'
              ? labels[i]
              : '${labels[i]}: ${_preview(fields[i], document.hasSecret(id, fields[i]) ? true : values[fields[i]])}',
        'Back',
      ]);
      if (choice == null || choice == fields.length) break;
      final field = fields[choice];
      if (field == 'generation') {
        try {
          await _generation(document, provider: id, staged: true);
        } on FormatException catch (error) {
          await _menu('Check provider settings', [error.message, 'Back']);
        }
      } else if (field == 'api_key' || field == 'auth_token') {
        await _editCredential(document, id, field);
      } else if (field == 'base_url') {
        await _editEndpoint(values);
      } else if (field == 'wire') {
        final wires = ['Provider default', 'openai', 'anthropic', 'gemini'];
        final wire = await _menu('Wire protocol', wires);
        if (wire != null) {
          if (wire == 0) {
            values.remove('wire');
          } else {
            values['wire'] = wires[wire];
            // An explicit wire requires an explicit endpoint, even when unchanged.
            if (builtin != null && !values.containsKey('base_url'))
              values['base_url'] = builtin.baseUrl;
          }
        }
      } else {
        await _field(values, field, labels[choice],
            secret: field == 'api_key' || field == 'auth_token',
            list: ['models', 'disabled_models', 'members'].contains(field),
            numeric: ['requests_per_minute', 'min_request_interval_ms']
                .contains(field),
            suggestions: field == 'members'
                ? ids
                : field == 'output_token_field'
                    ? ['max_tokens', 'max_completion_tokens']
                    : ['models', 'disabled_models'].contains(field)
                        ? (builtin?.models.keys.toList() ?? [])
                        : const []);
      }
    }
  }

  String _preview(String field, Object? value) {
    if (value == null) return 'default';
    if (field == 'base_url' && !validProviderEndpoint(value.toString()))
      return 'Invalid URL';
    if (field == 'api_key' || field == 'auth_token') return 'configured';
    return value is List
        ? value.join(', ')
        : value is int
            ? formatInteger(value)
            : value.toString();
  }

  List<String> _list(String text) =>
      text.split(',').map((v) => v.trim()).where((v) => v.isNotEmpty).toList();

  Future<bool> _field(Map<String, dynamic> values, String key, String label,
      {bool secret = false,
      bool list = false,
      bool numeric = false,
      List<String> suggestions = const []}) async {
    final old = values[key];
    final value = await _edit(
        label, old is List ? old.join(', ') : old?.toString() ?? '',
        secret: secret, numeric: numeric, suggestions: suggestions);
    if (value == null) return false;
    if (numeric && value.isNotEmpty) {
      final number = int.tryParse(value);
      if (number == null || number < 0) {
        await _menu('Enter a nonnegative integer', ['Back']);
        return false;
      }
      values[key] = number;
    } else if (list) {
      values[key] = _list(value);
    } else if (value.isEmpty) {
      values.remove(key);
    } else {
      values[key] = value;
    }
    return true;
  }

  void _show(List<String> lines, {(int, int)? cursor, String? contextLine}) {
    final target = _frame;
    if (lines.isEmpty) return;
    final boxed = target.width >= 4 && target.height >= 4;
    final scopeRows = boxed && target.height >= 6 ? 1 : 0;
    final title = _title(lines.first);
    final body = [
      if (scopeRows > 0) contextLine ?? _scopeLine,
      ...lines.skip(1).take((lines.length - 2).clamp(0, lines.length))
    ];
    final visible = boxed
        ? dialogBoxLines(
            width: target.width,
            height: target.height,
            title: title,
            body: body,
            footer: lines.length > 1 ? lines.last : '',
            paint: (text) => screen.colorize(screen.theme.border.focus, text))
        : [title, ...body, if (lines.length > 1) lines.last]
            .take(target.height)
            .map((v) => clipDialogText(v, target.width))
            .toList();
    screen.frame(() {
      _overlay.update(bounds: target, lines: visible);
      if (cursor != null && target.height > 0 && target.width > 0) {
        _cursor.place(
            target.row + (cursor.$1 + scopeRows).clamp(0, target.height - 1),
            target.col +
                (cursor.$2 + (boxed ? 2 : 0)).clamp(0, target.width - 1));
      } else {
        _cursor.hide();
      }
    });
  }

  String _compactRow(String row) {
    final split = row.indexOf(': ');
    if (split <= 0 || row.startsWith('Scope:')) return row;
    final name = row.substring(0, split);
    final value = row.substring(split + 2);
    final column = (_contentWidth ~/ 2).clamp(12, 32);
    if (_contentWidth < 32 || visibleWidth(name) >= column) return row;
    return '$name${' ' * (column - visibleWidth(name))}$value';
  }

  int get _pluginCellWidth => _contentWidth >= 60 ? 10 : 5;
  int get _pluginNameWidth =>
      (_contentWidth - 2 - 4 * _pluginCellWidth).clamp(1, _menuWidth);
  String _pluginCell(String text) =>
      clipDialogText(text, _pluginCellWidth).padRight(_pluginCellWidth);
  String _pluginName(String name) =>
      clipDialogText(name, _pluginNameWidth).padRight(_pluginNameWidth);
  String _pluginColumnsHeader() => '  ${_pluginName('Plugin')}${[
        for (final name in _contentWidth >= 60
            ? ['Session', 'Workspace', 'Global', 'All']
            : ['Sess', 'Work', 'Glob', 'All'])
          _pluginCell(name),
      ].join()}';

  /// Scope cells show what each scope resolves to — there is no inherit
  /// glyph. A check mark means that scope's world has the plugin on; empty
  /// means off. All summarizes the three, with `~` when they disagree.
  String _pluginColumnsRow(String id, List<bool> values, int column) {
    final all = values.every((v) => v)
        ? '✓'
        : values.every((v) => !v)
            ? ' '
            : '~';
    return '${_pluginName(id)}${[
      for (var i = 0; i < 4; i++)
        _pluginCell(
            '${column == i ? '>' : ' '}[${i == 3 ? all : values[i] ? '✓' : ' '}]'),
    ].join()}';
  }

  // Read-only help has no selection, search field or settings scope.
  // Reflow it on resize and return to the same row in the parent.
  Future<void> _help(String title, List<String> paragraphs) async {
    final parent = _paint;
    var top = 0, page = 1, last = 0;
    void paint() {
      final lines = [
        for (final paragraph in paragraphs)
          if (paragraph.isEmpty)
            ''
          else
            ...wrapDialogWords(paragraph, _contentWidth)
      ];
      page = (_frame.height - 4).clamp(1, _menuMaxHeight);
      last = (lines.length - page).clamp(0, lines.length);
      top = top.clamp(0, last);
      final visible = lines.skip(top).take(page).toList();
      final hasHeader = _frame.height >= 6;
      _show([
        last == 0
            ? title
            : '$title · ${top + 1}–${top + visible.length}/${lines.length}',
        ...visible.skip(hasHeader ? 1 : 0),
        navigationHints(_contentWidth,
            action: last > 0 ? '↑↓ scroll' : 'Enter back',
            extra: [if (last > 0) 'PgUp/PgDn', if (last > 0) 'Home/End']),
      ], contextLine: visible.firstOrNull ?? '');
    }

    _paint = paint;
    try {
      while (!_cancelled) {
        paint();
        switch (await _nextEvent()) {
          case EscapeKey() ||
                ControlKey(code: ControlCode.ctrlC || ControlCode.enter) ||
                CharInput(text: '?'):
            return;
          case ArrowKey(:final direction):
            top += switch (direction) {
              ArrowDirection.up => -1,
              ArrowDirection.down => 1,
              ArrowDirection.pageUp => -page,
              ArrowDirection.pageDown => page,
              _ => 0,
            };
          case ScrollEvent(:final up):
            top += up ? -3 : 3;
          case EditingKey(action: EditingAction.home):
            top = 0;
          case EditingKey(action: EditingAction.end):
            top = last;
          default:
            break;
        }
      }
    } finally {
      _paint = parent;
    }
  }

  Future<int?> _menu(String title, List<String> items,
      {int initialSelected = 0,
      String initialQuery = '',
      void Function(String)? onQuery,
      bool checkboxes = false,
      String Function()? contextLine,
      String Function(int)? rowFor,
      void Function(int)? onHorizontal,
      String Function(int)? detailFor,
      String Function(int)? descriptionFor,
      bool showDescription = false,
      void Function()? onAbout,
      void Function()? onReset,
      List<String> Function()? itemsNow,
      List<String> Function(String)? itemsForQuery,
      bool Function(int)? canToggle,
      List<String> Function()? keysNow,
      void Function(int)? onSelected,
      bool Function()? valid}) async {
    final list = DialogList();
    var selected = initialSelected;
    var query = initialQuery;
    var beforeSearch = initialSelected;
    String? selectedKey = initialSelected < items.length
        ? (keysNow?.call() ?? items)[initialSelected]
        : null;
    List<int> matches() => [
          for (var i = 0; i < items.length; i++)
            if (items[i].toLowerCase().contains(query.toLowerCase())) i
        ];
    _paint = () {
      items = itemsNow?.call() ?? items;
      items = itemsForQuery?.call(query) ?? items;
      final filtered = matches();
      final bounds = _frame;
      final bodyHeight = (bounds.height -
              (bounds.height >= 4 ? 3 : 2) -
              (bounds.height >= 6 ? 1 : 0))
          .clamp(1, _menuMaxHeight);
      final titleRows = 1;
      final footerRows = 1;
      final searchRows = bodyHeight >= (showDescription ? 3 : 2) ? 1 : 0;
      // Reserve a stable description area in plugin selectors. On short
      // screens it takes precedence over status, with at least one item left
      // visible. The full text remains available through ?.
      final inlineDescription = showDescription && descriptionFor != null;
      final detailRows =
          bodyHeight >= 3 && (!inlineDescription || bodyHeight >= 5) ? 1 : 0;
      final descriptionRows = inlineDescription
          ? (bodyHeight - searchRows - detailRows - 1).clamp(0, 3)
          : 0;
      final room = (bodyHeight - searchRows - detailRows - descriptionRows)
          .clamp(1, _menuMaxHeight);
      list.begin(bounds, room);
      final footer = navigationHints(_contentWidth,
          action: filtered.isEmpty
              ? ''
              : checkboxes
                  ? 'Space toggle'
                  : 'Enter select',
          back: query.isEmpty ? 'back' : 'clear',
          extra: [
            if (onHorizontal != null)
              '←→ column'
            else if (_availableScopes.length > 1)
              'Tab scope',
            if (canToggle != null) 'Space toggle',
            if (descriptionFor != null) '? help',
            if (onReset != null) 'Ctrl-R inherit',
            '↑↓ move',
            if (filtered.length > room) 'PgUp/PgDn',
          ]);
      if (filtered.isEmpty) {
        _show([
          if (titleRows > 0)
            contextLine != null && bounds.height < 6 ? contextLine() : title,
          if (searchRows > 0) 'Find: $query',
          if (room > 0) 'No matches · backspace to edit',
          for (var i = 1; i < room; i++) '',
          for (var i = 0; i < detailRows; i++) '',
          for (var i = 0; i < descriptionRows; i++) '',
          if (footerRows > 0) footer,
        ], contextLine: contextLine?.call());
        return;
      }
      selected = selected.clamp(0, filtered.length - 1);
      final keys = keysNow?.call() ?? items;
      if (selectedKey != null) {
        final previous = filtered.indexWhere((i) => keys[i] == selectedKey);
        if (previous >= 0) selected = previous;
      }
      selectedKey = keys[filtered[selected]];
      final shownRows = room.clamp(0, filtered.length);
      final start = list.first(selected, filtered.length);
      for (var i = 0; i < shownRows; i++) {
        list.mark(i + searchRows + (bounds.height >= 6 ? 2 : 1), start + i);
      }
      final description = descriptionRows == 0
          ? const <String>[]
          : wrapDialogWords(descriptionFor!(filtered[selected]), _contentWidth);
      final heading = filtered.length > room
          ? '$title · ${list.position(selected, filtered.length)}'
          : title;
      _show([
        if (titleRows > 0)
          contextLine != null && bounds.height < 6 ? contextLine() : heading,
        if (searchRows > 0) query.isEmpty ? 'Type to filter' : 'Find: $query',
        for (var i = start; i < start + shownRows; i++)
          '${selected == i ? '›' : ' '} ${rowFor?.call(filtered[i]) ?? _compactRow(items[filtered[i]])}',
        for (var i = shownRows; i < room; i++) '',
        if (detailRows > 0) detailFor?.call(filtered[selected]) ?? '',
        for (var i = 0; i < descriptionRows; i++)
          if (i < description.length)
            i == descriptionRows - 1 && description.length > descriptionRows
                ? '${clipDialogText(description[i], (_contentWidth - 1).clamp(0, _contentWidth))}…'
                : description[i]
          else
            '',
        if (footerRows > 0) footer,
      ], contextLine: contextLine?.call());
    };
    while (true) {
      if (_cancelled) return null;
      if (valid?.call() == false) return null;
      repaint();
      final event = await _nextEvent();
      if (valid?.call() == false) return null;
      if (event == null) continue;
      repaint();
      final filtered = matches();
      if (event is MouseEvent) {
        final hit = list.hit(event);
        if (hit == null) continue;
        if (hit == selected) {
          onQuery?.call(query);
          onSelected?.call(filtered[selected]);
          return filtered[selected];
        }
        selected = hit;
        selectedKey = null;
        continue;
      }
      if (list.move(event, selected, filtered.length) case final index?) {
        selected = index;
        selectedKey = null;
        continue;
      }
      switch (event) {
        case ControlKey(code: ControlCode.tab || ControlCode.backtab)
            when onHorizontal != null:
          onHorizontal(event.code == ControlCode.tab ? 1 : -1);
        case ArrowKey(direction: ArrowDirection.left) when onHorizontal != null:
          onHorizontal(-1);
        case ArrowKey(direction: ArrowDirection.right)
            when onHorizontal != null:
          onHorizontal(1);
        case ControlKey(code: ControlCode.tab || ControlCode.backtab)
            when _availableScopes.isNotEmpty:
          final scopes =
              SettingScope.values.where(_availableScopes.contains).toList();
          _scope = scopes[(scopes.indexOf(_scope) +
                  (event.code == ControlCode.tab ? 1 : -1)) %
              scopes.length];
        case EscapeKey():
          if (query.isEmpty) return null;
          query = '';
          selected = beforeSearch;
          selectedKey = null;
          list.reset();
        case ControlKey(code: ControlCode.ctrlC):
          return null;
        case ControlKey(code: ControlCode.enter):
          if (filtered.isNotEmpty) {
            onQuery?.call(query);
            onSelected?.call(filtered[selected]);
            return filtered[selected];
          }
        case CharInput(text: '?') when onAbout != null:
          if (filtered.isNotEmpty) {
            onAbout();
            onQuery?.call(query);
            return filtered[selected];
          }
        case CharInput(text: '?') when descriptionFor != null:
          if (filtered.isNotEmpty) {
            final paint = _paint;
            try {
              await _help('About $title', [descriptionFor(filtered[selected])]);
            } finally {
              _paint = paint;
            }
          }
        case CharInput(text: ' ')
            when checkboxes ||
                filtered.isNotEmpty &&
                    canToggle?.call(filtered[selected]) == true:
          if (filtered.isNotEmpty) {
            onQuery?.call(query);
            onSelected?.call(filtered[selected]);
            return filtered[selected];
          }
        case ControlKey(code: ControlCode.ctrlR) when onReset != null:
          if (filtered.isNotEmpty) {
            onReset();
            onQuery?.call(query);
            onSelected?.call(filtered[selected]);
            return filtered[selected];
          }
        case CharInput():
        case PasteInput():
        case EditingKey(action: EditingAction.killToStart):
        case ControlKey(code: ControlCode.backspace):
          final text = DialogList.filter(event, query);
          if (text == null || text == query) continue;
          if (query.isEmpty) beforeSearch = selected;
          query = text;
          selected = query.isEmpty ? beforeSearch : 0;
          selectedKey = null;
          list.reset();
        default:
          break;
      }
    }
  }

  Future<String?> _edit(String label, String initial,
      {bool secret = false,
      String? Function(String)? validate,
      bool numeric = false,
      List<String> suggestions = const [],
      void Function(TextLineInput, String?)? inline,
      bool Function()? valid}) async {
    var input = TextLineInput(buffer: initial, cursor: initial.length);
    String? error;
    _paint = () {
      if (inline != null) return inline(input, error);
      final view = textFieldView(input,
          width: _contentWidth, secret: secret, numeric: numeric);
      _show([
        label,
        view.text,
        error ??
            navigationHints(_contentWidth,
                action: 'Enter accept',
                back: 'cancel',
                extra: [
                  if (suggestions.isNotEmpty) 'Tab complete',
                  'Ctrl-U clear'
                ])
      ], cursor: (
        1,
        view.cursorColumn
      ));
    };
    while (true) {
      if (valid?.call() == false) return null;
      repaint();
      final event = await _nextEvent();
      if (valid?.call() == false) return null;
      if (event == null) continue;
      error = null;
      switch (event) {
        case EscapeKey():
          return null;
        case ControlKey(code: ControlCode.ctrlC):
          return null;
        case ControlKey(code: ControlCode.enter):
          error = validate?.call(input.buffer);
          if (error != null) continue;
          return input.buffer;
        case ControlKey(code: ControlCode.tab):
          if (!secret) {
            final before = input.buffer.substring(0, input.cursor);
            final start = before.lastIndexOf(',') + 1;
            final prefix = before.substring(start).trimLeft();
            final options =
                suggestions.where((v) => v.startsWith(prefix)).toList();
            if (options.isNotEmpty) {
              final replacement =
                  '${before.substring(0, start)}${start > 0 ? ' ' : ''}${options.first}';
              input = TextLineInput(
                  buffer: replacement + input.buffer.substring(input.cursor),
                  cursor: replacement.length);
            }
          }
        case CharInput(:final text):
        case PasteInput(:final text):
          final value = numeric
              ? _numericText(text)
              : text.replaceAll(RegExp(r'[\r\n]'), '');
          if (value == null) {
            error = 'Enter a nonnegative integer (commas are allowed).';
          } else {
            input = input.insert(value);
          }
        default:
          input = _editKey(input, event) ?? input;
      }
    }
  }

  String? _numericText(String text) {
    text = text.trim();
    return RegExp(r'^(?:\d+|\d{1,3}(?:,\d{3})+)$').hasMatch(text)
        ? text.replaceAll(',', '')
        : null;
  }

  TextLineInput? _editKey(TextLineInput input, InputEvent event) =>
      switch (event) {
        ControlKey(code: ControlCode.backspace) => input.backspace(),
        ArrowKey(
          direction: ArrowDirection.left,
          :final hasAlt,
          :final hasCtrl
        ) =>
          hasAlt || hasCtrl ? input.moveWordLeft() : input.moveLeft(),
        ArrowKey(
          direction: ArrowDirection.right,
          :final hasAlt,
          :final hasCtrl
        ) =>
          hasAlt || hasCtrl ? input.moveWordRight() : input.moveRight(),
        EditingKey(action: EditingAction.home) => input.moveHome(),
        EditingKey(action: EditingAction.end) => input.moveEnd(),
        EditingKey(action: EditingAction.delete) => input.deleteForward(),
        EditingKey(action: EditingAction.killToStart) => const TextLineInput(),
        EditingKey(action: EditingAction.killToEnd) => input.killToEnd(),
        EditingKey(action: EditingAction.deleteWordBackward) =>
          input.killWordBackward(),
        EditingKey(action: EditingAction.deleteWordForward) =>
          input.killWordForward(),
        _ => null,
      };
}
