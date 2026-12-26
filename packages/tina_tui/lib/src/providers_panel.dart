part of 'settings_panel.dart';

enum _Kind {
  provider,
  enabled,
  key,
  url,
  test,
  model,
  addModel,
  advanced,
  addProvider
}

typedef _Row = ({_Kind kind, String label, String? id});

/// A list and a separate detail page sharing one transaction. Navigating the
/// catalog must never create a provider table or start editing a credential.
final class _ProviderEditor {
  _ProviderEditor(
      this.panel, this.draft, this.descriptors, this.provider, String? model)
      : direct = provider != null {
    if (model != null) {
      final index =
          rows.indexWhere((r) => r.kind == _Kind.model && r.id == model);
      if (index >= 0) focus = index;
    }
  }
  final SettingsPanel panel;
  final ProviderDraft draft;
  final List<ProviderOption> descriptors;
  final bool direct;
  final list = DialogList();
  String? provider;
  String query = '', previousQuery = '';
  int focus = 0, previousFocus = 0;
  String? message;
  final removed = <String, dynamic>{};
  final checks = <String, String>{};

  Map<String, dynamic> get providers => draft.table('providers');
  Map<String, dynamic> get defaults => draft.table('default');
  String get defaultId => defaults['provider'] as String? ?? 'anthropic';
  ProviderOption? descriptor(String id) =>
      descriptors.where((option) => option.id == id).firstOrNull;
  Map<String, dynamic> fields(String id) =>
      (providers[id] ?? removed[id] ?? <String, dynamic>{})
          as Map<String, dynamic>;
  bool enabled(String id) => providers.containsKey(id) || id == defaultId;
  String name(String id) =>
      fields(id)['name'] as String? ?? descriptor(id)?.name ?? id;
  Map<String, String> models(String id) =>
      providerModels(descriptor(id), fields(id));
  Map<String, int> contextWindows(String id) =>
      Map<String, int>.from(fields(id)['context_windows'] as Map? ?? {});
  int automaticContextWindow(String id, String model) =>
      descriptor(id)?.contextWindows[model] ?? draft.defaultContextWindow;
  String endpoint(String id) =>
      fields(id)['base_url'] as String? ?? descriptor(id)?.baseUrl ?? '';
  String keyField(String id) => draft.hasSecret(id, 'auth_token') ||
          draft.secretEdits.containsKey('$id/auth_token')
      ? 'auth_token'
      : 'api_key';
  Set<String> disabled(String id) =>
      (fields(id)['disabled_models'] as List? ?? const [])
          .cast<String>()
          .toSet();
  Set<String> get ids =>
      {...descriptors.map((d) => d.id), ...providers.keys, ...removed.keys};
  Map<String, dynamic> enable(String id) =>
      providers.putIfAbsent(id, () => removed.remove(id) ?? <String, dynamic>{})
          as Map<String, dynamic>;

  List<_Row> get rows {
    final id = provider;
    final term = query.toLowerCase();
    if (id == null) {
      return [
        for (final key in ids)
          if ('$key ${name(key)}'.toLowerCase().contains(term) ||
              models(key).entries.any(
                  (m) => '${m.key} ${m.value}'.toLowerCase().contains(term)))
            (
              kind: _Kind.provider,
              id: key,
              label:
                  '${enabled(key) ? '☑' : '☐'} ${name(key)}  ${key == defaultId ? '· Default ' : ''}›'
            ),
        (kind: _Kind.addProvider, id: null, label: '+ Add provider'),
      ];
    }
    final field = keyField(id);
    final secret = switch (draft.secret(id, field).action) {
      SecretAction.replace => 'Replacement pending',
      SecretAction.clear => 'Removal pending',
      SecretAction.keep => draft.hasSecret(id, field)
          ? 'Configured'
          : descriptor(id)?.keyEnvVar.isNotEmpty == true
              ? 'Unset · env ${descriptor(id)!.keyEnvVar}'
              : 'Unset',
    };
    final off = disabled(id);
    final windows = contextWindows(id);
    final url = endpoint(id);
    return [
      if (query.isEmpty) ...[
        (
          kind: _Kind.enabled,
          id: id,
          label:
              'Enabled     ${enabled(id) ? 'On' : 'Off'}${id == defaultId ? ' · Default' : ''}'
        ),
        (
          kind: _Kind.key,
          id: id,
          label: '${field == 'api_key' ? 'API key   ' : 'Auth token'}  $secret'
        ),
        (
          kind: _Kind.url,
          id: id,
          label:
              'Base URL    ${url.isEmpty ? 'Unset' : validProviderEndpoint(url) ? url : 'Invalid URL'}'
        ),
        (
          kind: _Kind.test,
          id: id,
          label: 'Test connection  ${checks[url] ?? '›'}'
        ),
      ],
      for (final model in models(id).entries)
        if ('${model.key} ${model.value}'.toLowerCase().contains(term))
          (
            kind: _Kind.model,
            id: model.key,
            label:
                '${off.contains(model.key) ? '☐' : '☑'} ${model.value}${id == defaultId && model.key == defaults['model'] ? ' · Default' : ''}'
                ' · Context ${formatInteger(windows[model.key] ?? automaticContextWindow(id, model.key))} tokens'
                '${windows.containsKey(model.key) ? '' : ' (auto)'}'
          ),
      (kind: _Kind.addModel, id: null, label: '+ Add model'),
      if (query.isEmpty)
        (kind: _Kind.advanced, id: id, label: 'Advanced settings ›'),
    ];
  }

  void paint() {
    final frame = panel._frame;
    final items = rows;
    focus = focus.clamp(0, items.length - 1);
    final context = frame.height >= 6;
    final room = (frame.height - (context ? 5 : 4)).clamp(1, items.length);
    list.begin(frame, room);
    final first = list.first(focus, items.length);
    final id = provider;
    final title = id == null ? 'Providers & models' : name(id);
    final hint = switch (items[focus].kind) {
      _Kind.key => 'Enter replace · Ctrl-U clear',
      _Kind.enabled => 'Space toggle',
      _Kind.model => 'Enter context window · Space toggle',
      _Kind.test => 'Enter test without credentials',
      _Kind.url => 'Enter edit',
      _ => 'Enter open',
    };
    final total = id == null ? 'providers' : 'models';
    final count = list.position(focus, items.length);
    final search = query.isEmpty ? 'Type to filter $total' : 'Find: $query';
    final lines = <String>[
      '${draft.hasChanges ? 'Unsaved · ' : ''}$title · $count',
    ];
    for (var i = first; i < first + room; i++) {
      list.mark(i - first + (context ? 2 : 1), i);
      final text =
          '${i == focus ? '›' : ' '} ${clipDialogText(items[i].label, panel._contentWidth - 2)}';
      lines.add(i == focus
          ? panel.screen.colorize(panel.screen.theme.border.focus, text)
          : text);
    }
    final back = query.isEmpty ? 'back' : 'clear';
    final bindings = hint.split(' · ');
    final actions = navigationHints(panel._contentWidth,
        action: bindings.first,
        back: back,
        extra: [
          if (draft.hasChanges) 'F2 save',
          ...bindings.skip(1),
          if (items[focus].kind == _Kind.provider) 'Space toggle',
          if (draft.hasChanges) 'Ctrl-S save',
          if (items.length > room) 'PgUp/PgDn',
        ]);
    lines.add(message ?? actions);
    var contextLine = '$search · ${panel._scopeLine}';
    if (id != null && query.isEmpty) {
      final catalog = models(id);
      final off = disabled(id);
      final count = catalog.keys.where((key) => !off.contains(key)).length;
      contextLine += ' · $count/${catalog.length} models enabled';
    }
    panel._show(lines, contextLine: contextLine);
  }

  void open(String id) {
    previousFocus = focus;
    previousQuery = query;
    provider = id;
    query = '';
    focus = 0;
  }

  Future<void> toggle(String id) async {
    if (!enabled(id)) {
      enable(id);
    } else if (id == defaultId) {
      message = 'Choose a different default model first';
    } else if (await panel._menu(
            'Remove ${name(id)} and its credentials on save?',
            ['Keep provider', 'Remove provider']) ==
        1) {
      removed[id] = providers.remove(id);
    }
  }

  Future<void> activate(_Row row, {bool toggleModel = false}) async {
    final id = provider;
    if (id == null) {
      if (row.kind == _Kind.provider) {
        open(row.id!);
        return;
      }
      final value = await panel._edit('New provider ID', '',
          validate: (value) =>
              !RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]*$').hasMatch(value.trim())
                  ? 'Start with a letter. Use letters, digits, - or _'
                  : ids.contains(value.trim())
                      ? 'Provider already exists'
                      : null);
      if (value != null) {
        enable(value.trim())['wire'] = 'openai';
        open(value.trim());
      }
      return;
    }
    switch (row.kind) {
      case _Kind.enabled:
        await toggle(id);
      case _Kind.key:
        final field = keyField(id);
        await panel._editCredential(draft, id, field);
        if (draft.secret(id, field).action == SecretAction.replace) enable(id);
      case _Kind.url:
        final current = fields(id);
        final old = current['base_url'];
        await panel._editEndpoint(current);
        if (old != current['base_url']) {
          final target = enable(id);
          if (current.containsKey('base_url'))
            target['base_url'] = current['base_url'];
        }
      case _Kind.test:
        final url = endpoint(id);
        if (!validProviderEndpoint(url)) {
          message = 'Set a valid HTTP or HTTPS base URL first';
          return;
        }
        checks[url] = 'Checking…';
        paint();
        try {
          final status = await panel._management.testEndpoint(url);
          checks[url] = 'Reached · HTTP $status';
        } on TimeoutException {
          checks[url] = 'Timed out';
        } catch (_) {
          checks[url] = 'Failed · check URL and network access';
        }
      case _Kind.model:
        final model = row.id!;
        if (toggleModel) {
          final off = disabled(id);
          if (!off.remove(model)) off.add(model);
          final target = enable(id);
          if (off.isEmpty) {
            target.remove('disabled_models');
          } else {
            target['disabled_models'] = off.toList();
          }
        } else {
          final windows = contextWindows(id);
          final automatic = formatInteger(automaticContextWindow(id, model));
          final value = await panel._edit('Context window (blank = $automatic)',
              windows[model]?.toString() ?? '',
              numeric: true,
              validate: (text) => text.isEmpty || (int.tryParse(text) ?? 0) > 0
                  ? null
                  : 'Enter a positive token count');
          if (value == null) return;
          final window = int.tryParse(value);
          if (window == windows[model]) return;
          if (window == null) {
            windows.remove(model);
          } else {
            windows[model] = window;
          }
          final target = enable(id);
          if (windows.isEmpty) {
            target.remove('context_windows');
          } else {
            target['context_windows'] = windows;
          }
        }
      case _Kind.addModel:
        final text = await panel._edit('New model ID or id|Name', '',
            validate: (text) => text.split('|').first.trim().isEmpty
                ? 'Enter a model ID'
                : null);
        if (text == null) return;
        final model = text.split('|').first.trim();
        final target = enable(id);
        final specs = List<String>.from(target['models'] as List? ?? []);
        specs.removeWhere((s) => s.split('|').first.trim() == model);
        target['models'] = [...specs, text.trim()];
        target['disabled_models'] = (disabled(id)..remove(model)).toList();
        query = '';
        focus = rows.indexWhere((r) => r.kind == _Kind.model && r.id == model);
      case _Kind.advanced:
        if (removed.containsKey(id)) {
          message = 'Enable this provider before editing advanced settings';
          return;
        }
        final wasEnabled = providers.containsKey(id);
        final value = enable(id);
        try {
          await panel._providerFields(draft, descriptors, id);
        } finally {
          if (!wasEnabled &&
              value.isEmpty &&
              !draft.secretEdits.keys.any((key) => key.startsWith('$id/')))
            providers.remove(id);
        }
      default:
        break;
    }
  }

  Future<bool> run() async {
    while (!panel._cancelled) {
      panel._paint = paint;
      paint();
      final event = await panel._formEvent();
      if (panel._cancelled) break;
      message = null;
      final items = rows;
      final row = items[focus];
      final next = list.move(event, focus, items.length);
      if (next != null) {
        focus = next;
      } else if (event is MouseEvent) {
        final index = list.hit(event);
        if (index == focus) {
          await activate(row);
        } else if (index != null) {
          focus = index;
        }
      } else if (event is EscapeKey ||
          event is ControlKey && event.code == ControlCode.ctrlC) {
        if (query.isNotEmpty) {
          query = '';
          focus = 0;
        } else if (provider != null && !direct) {
          provider = null;
          query = previousQuery;
          focus = previousFocus;
        } else if (!draft.hasChanges || await panel._discardDraft()) {
          return false;
        }
      } else if (event is ControlKey && event.code == ControlCode.ctrlS ||
          event is FunctionKey && event.code == FunctionKeyCode.f2) {
        if (disabled(defaultId).contains(defaults['model'])) {
          final previous = defaults['model'];
          await panel._defaultModel(draft, descriptors);
          if (defaults['model'] == previous ||
              disabled(defaultId).contains(defaults['model'])) {
            message = 'Select an enabled default model to save';
            continue;
          }
        }
        if (!draft.hasChanges) return false;
        try {
          panel._management.saveDraft(draft);
          panel._saved();
          return true;
        } on FormatException catch (error) {
          message = error.message;
        } on SettingsConflict {
          rethrow;
        } catch (_) {
          message = 'Could not save · check configuration and permissions';
        }
      } else if (event is EditingKey &&
          event.action == EditingAction.killToStart &&
          row.kind == _Kind.key) {
        final id = provider!;
        final field = keyField(id);
        if (draft.hasSecret(id, field) &&
            await panel._menu('Clear saved credential?', ['Keep', 'Clear']) ==
                1) {
          draft.editSecret(id, field, const SecretEdit.clear());
        }
      } else if (event is CharInput &&
          event.text == ' ' &&
          row.kind == _Kind.provider) {
        await toggle(row.id!);
      } else if (event is ControlKey && event.code == ControlCode.enter ||
          event is ArrowKey && event.direction == ArrowDirection.right ||
          event is CharInput &&
              event.text == ' ' &&
              (row.kind == _Kind.enabled || row.kind == _Kind.model)) {
        await activate(row,
            toggleModel: event is CharInput && event.text == ' ');
      } else if ((event is PasteInput || event is CharInput) &&
          row.kind == _Kind.key) {
        message = 'Press Enter to replace the credential';
      } else if (DialogList.filter(event, query) case final text?) {
        focus = 0;
        query = text;
      }
    }
    return false;
  }
}
