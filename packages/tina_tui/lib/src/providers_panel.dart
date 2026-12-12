import 'package:tina_console/tina_console.dart';
import 'settings_management.dart';

enum _Kind {
  search,
  provider,
  key,
  url,
  separator,
  model,
  addModel,
  advanced,
  addProvider
}

typedef _Row = ({_Kind kind, String id, String? model});

/// Provider and model changes stay in the draft until explicitly applied.
final class ProvidersPanel {
  ProvidersPanel(
      {required this.screen,
      required this.readEvent,
      required this.draft,
      required this.descriptors,
      required this.editAdvanced,
      required this.onShow,
      String? initialProvider,
      String? initialModel,
      this.bounds,
      this.contextLine,
      this.title = 'Providers & models'}) {
    _checked.addAll(providers.keys);
    // The configured default is active even when it uses only built-in
    // settings or an environment credential and has no provider table yet.
    final selected =
        draft.table('default')['provider'] as String? ?? 'anthropic';
    if (_ids.contains(selected)) _checked.add(selected);
    for (final id in _ids) {
      _disabled[id] = _checked.contains(id)
          ? _disabledModels(id)
          : _models(id).keys.toSet();
    }
    if (initialProvider != null && _ids.contains(initialProvider)) {
      _expanded.add(initialProvider);
      _focus = _rows.indexWhere((row) =>
          row.id == initialProvider &&
          (initialModel == null
              ? row.kind == _Kind.provider
              : row.model == initialModel));
      if (_focus < 0) _focus = 1;
    }
  }
  final Screen screen;
  final Future<InputEvent> Function() readEvent;
  final ProviderDraft draft;
  Map<String, dynamic> get providers => draft.table('providers');
  final List<ProviderOption> descriptors;
  final Future<void> Function(String) editAdvanced;
  final void Function() onShow;
  final Rect Function()? bounds;
  final String Function()? contextLine;
  final String title;
  final _checked = <String>{}, _expanded = <String>{};
  final _disabled = <String, Set<String>>{};
  final _dismissedHint = <String>{};
  late final OverlayRegion _overlay;
  int _focus = 1, _offset = 0;
  String _query = '', _entry = '';
  _Row? _adding;
  bool _open = false;

  List<String> get _ids =>
      {...descriptors.map((d) => d.id), ...providers.keys}.toList();
  ProviderOption? _descriptor(String id) =>
      descriptors.where((d) => d.id == id).firstOrNull;
  Map<String, dynamic> _values(String id) =>
      providers.putIfAbsent(id, () => <String, dynamic>{})
          as Map<String, dynamic>;
  Set<String> _disabledModels(String id) =>
      (((providers[id] as Map?)?['disabled_models'] as List?) ?? const [])
          .cast<String>()
          .toSet();
  Map<String, String> _models(String id) => providerModels(
      _descriptor(id), (providers[id] as Map?)?.cast<String, dynamic>() ?? {});
  String _name(String id) =>
      (providers[id] as Map?)?['name'] as String? ??
      _descriptor(id)?.name ??
      id;
  String _keyField(String id) =>
      (draft.configuredSecrets.contains('$id/auth_token') ||
              draft.secretEdits.containsKey('$id/auth_token'))
          ? 'auth_token'
          : 'api_key';

  bool _matches(String id) {
    final query = _query.toLowerCase();
    return '$id ${_name(id)}'.toLowerCase().contains(query) ||
        _models(id)
            .entries
            .any((m) => '${m.key} ${m.value}'.toLowerCase().contains(query));
  }

  List<_Row> get _rows => [
        (kind: _Kind.search, id: '', model: null),
        for (final id in _ids)
          if (_matches(id)) ...[
            (kind: _Kind.provider, id: id, model: null),
            if (_expanded.contains(id)) ...[
              (kind: _Kind.key, id: id, model: null),
              (kind: _Kind.url, id: id, model: null),
              (kind: _Kind.separator, id: id, model: null),
              for (final model in _models(id).keys)
                (kind: _Kind.model, id: id, model: model),
              (kind: _Kind.addModel, id: id, model: null),
              (kind: _Kind.advanced, id: id, model: null),
            ],
          ],
        (kind: _Kind.addProvider, id: '', model: null),
      ];

  Future<bool> run() async {
    _overlay = OverlayRegion(screen, Rect.empty);
    final cursor = screen.claimCursor();
    _open = true;
    try {
      while (true) {
        repaint();
        final event = await readEvent();
        if (event is ControlKey && event.code == ControlCode.ctrlC)
          return false;
        if (_adding != null) {
          if (event is EscapeKey) {
            _adding = null;
            _entry = '';
            continue;
          }
          if (event is ControlKey && event.code == ControlCode.enter) {
            final text = _entry.trim();
            final adding = _adding!;
            if (adding.kind == _Kind.addProvider) {
              if (!RegExp(r'^[a-zA-Z][a-zA-Z0-9_-]*$').hasMatch(text) ||
                  _ids.contains(text)) continue;
              providers[text] = <String, dynamic>{'wire': 'openai'};
              _checked.add(text);
              _expanded.add(text);
              _disabled[text] = {};
              _query = '';
              _focus = _rows
                  .indexWhere((r) => r.id == text && r.kind == _Kind.provider);
            } else {
              if (text.isEmpty || text.split('|').first.trim().isEmpty)
                continue;
              final values = _values(adding.id);
              final models = List<String>.from(values['models'] as List? ?? []);
              final id = text.split('|').first.trim();
              models.removeWhere((m) => m.split('|').first.trim() == id);
              values['models'] = [...models, text];
              _checked.add(adding.id);
              _disabled[adding.id]!.remove(id);
            }
            _adding = null;
            _entry = '';
            continue;
          }
          _entry = _editText(_entry, event);
          continue;
        }
        if (event is EscapeKey) {
          if (_query.isEmpty) return false;
          _query = '';
          _focus = 1;
          continue;
        }
        if (event is ControlKey && event.code == ControlCode.ctrlS)
          return _apply();
        final rows = _rows;
        _focus = _focus.clamp(0, rows.length - 1);
        final row = rows[_focus];
        if (event is ArrowKey) {
          switch (event.direction) {
            case ArrowDirection.up:
              _focus = (_focus - 1).clamp(0, rows.length - 1);
            case ArrowDirection.down:
              _focus = (_focus + 1).clamp(0, rows.length - 1);
            case ArrowDirection.pageUp:
              _focus = (_focus - _room).clamp(0, rows.length - 1);
            case ArrowDirection.pageDown:
              _focus = (_focus + _room).clamp(0, rows.length - 1);
            case ArrowDirection.right:
              if (row.kind == _Kind.provider) _expanded.add(row.id);
            case ArrowDirection.left:
              if (row.kind == _Kind.provider) {
                _expanded.remove(row.id);
              } else if (row.id.isNotEmpty) {
                _focus = rows.indexWhere(
                    (r) => r.kind == _Kind.provider && r.id == row.id);
              }
          }
          continue;
        }
        if (row.kind == _Kind.search) {
          _query = _editText(_query, event);
          _offset = 0;
          continue;
        }
        if (row.kind == _Kind.key || row.kind == _Kind.url) {
          if (event is CharInput ||
              event is PasteInput ||
              event is EditingKey ||
              event is ControlKey && event.code == ControlCode.backspace) {
            final field =
                row.kind == _Kind.key ? _keyField(row.id) : 'base_url';
            final values = _values(row.id);
            final secret = row.kind == _Kind.key;
            final old = secret
                ? draft.secret(row.id, field).value ?? ''
                : values[field] as String? ?? '';
            final next = _editText(old, event);
            if (secret) {
              draft.editSecret(
                  row.id,
                  field,
                  next.isEmpty
                      ? const SecretEdit.clear()
                      : SecretEdit.replace(next));
              _checked.add(row.id);
              _dismissedHint.add(row.id);
            } else {
              if (next.isEmpty)
                values.remove(field);
              else
                values[field] = next;
              if (next != old) _checked.add(row.id);
            }
            continue;
          }
        }
        if (event is CharInput && event.text == ' ') {
          if (row.kind == _Kind.provider) {
            if (!_checked.add(row.id)) {
              _checked.remove(row.id);
              _expanded.remove(row.id);
            }
          } else if (row.kind == _Kind.model) {
            final disabled = _disabled[row.id]!;
            if (!disabled.add(row.model!)) {
              disabled.remove(row.model);
              _checked.add(row.id);
            }
          }
          continue;
        }
        if (event is CharInput ||
            event is PasteInput ||
            event is EditingKey ||
            event is ControlKey && event.code == ControlCode.backspace) {
          _query = _editText(_query, event);
          _focus = 1;
          _offset = 0;
          continue;
        }
        if (event is ControlKey && event.code == ControlCode.enter) {
          if (row.kind == _Kind.addModel || row.kind == _Kind.addProvider) {
            _adding = row;
            _entry = '';
            continue;
          }
          if (row.kind == _Kind.advanced) {
            _overlay.hide();
            _checked.add(row.id);
            _values(row.id);
            await editAdvanced(row.id);
            _disabled[row.id] = _disabledModels(row.id);
            continue;
          }
          return _apply();
        }
      }
    } finally {
      _open = false;
      _overlay.hide();
      _overlay.dispose();
      cursor.release();
    }
  }

  bool _apply() {
    for (final id in _checked) {
      _values(id)['disabled_models'] = _disabled[id]!.toList();
    }
    providers.removeWhere((id, _) => !_checked.contains(id));
    return true;
  }

  int get _room => (_height - 4 - (_height >= 6 && contextLine != null ? 1 : 0))
      .clamp(1, 10000);
  int get _height {
    if (bounds != null) return bounds!().height;
    final height = dialogArea(screen.layout).height;
    return (height ~/ 2).clamp(height < 12 ? height : 12, height);
  }

  void repaint() {
    if (!_open) return;
    onShow();
    final area = dialogArea(screen.layout);
    final rect = bounds?.call();
    final width = rect?.width ??
        (area.width - 4)
            .clamp(area.width < 40 ? area.width : 40, area.width.clamp(0, 70));
    final height = _height;
    final rows = _rows;
    _focus = _focus.clamp(0, rows.length - 1);
    if (_focus < _offset) _offset = _focus;
    if (_focus >= _offset + _room) _offset = _focus - _room + 1;
    _offset = _offset.clamp(0, (rows.length - _room).clamp(0, rows.length));
    final lines = <String>[
      if (height >= 6 && contextLine != null) contextLine!(),
    ];
    for (var i = _offset; i < rows.length && i < _offset + _room; i++) {
      final row = rows[i], focused = i == _focus;
      final text = switch (row.kind) {
        _Kind.search =>
          '  / ${_query.isEmpty && !focused ? '(type to filter providers)' : _query}${focused ? '▏' : ''}',
        _Kind.provider =>
          '${_checked.contains(row.id) ? '☑' : '☐'} ${_name(row.id)}',
        _Kind.key => _credential(row.id, focused),
        _Kind.url => _url(row.id, focused),
        _Kind.separator => '  ── models ──',
        _Kind.model =>
          '  ${_disabled[row.id]!.contains(row.model) ? '☐' : '☑'} ${_models(row.id)[row.model]!}',
        _Kind.addModel =>
          _adding == row ? '  ＋ $_entry▏' : '  ＋ add model id (or id|Name)',
        _Kind.advanced => '  Advanced settings…',
        _Kind.addProvider => _adding == row ? '＋ $_entry▏' : '＋ add provider',
      };
      final marker = focused
          ? '❯'
          : row.kind == _Kind.provider
              ? _expanded.contains(row.id)
                  ? '▾'
                  : '▸'
              : ' ';
      final shown = '$marker $text';
      lines.add(
          focused ? screen.colorize(screen.theme.border.focus, shown) : shown);
    }
    _overlay.update(
        bounds: rect ??
            Rect(
                row: area.row + (area.height - height) ~/ 2,
                col: area.col + (area.width - width) ~/ 2,
                width: width,
                height: height),
        lines: dialogBoxLines(
            width: width,
            height: height,
            title: title,
            body: lines,
            footer: _adding != null
                ? 'Enter confirm model or provider · Esc cancel entry'
                : 'Ctrl-S apply · ${_query.isEmpty ? "Esc cancel" : "Esc clear"} · → expand · Space toggle · type to filter',
            paint: (text) => screen.colorize(screen.theme.border.focus, text)));
  }

  String _credential(String id, bool focused) {
    final field = _keyField(id);
    final edit = draft.secret(id, field);
    final present = draft.hasSecret(id, field);
    final env = _descriptor(id)?.keyEnvVar ?? '';
    final hint = !present && !_dismissedHint.contains(id) && env.isNotEmpty
        ? '(or env $env)'
        : '';
    final masked = edit.action == SecretAction.replace
        ? '*' * (edit.value?.length ?? 0)
        : present
            ? '••••'
            : '';
    return '  ${field == 'auth_token' ? 'Auth token' : 'API key'}: $masked$hint${focused ? ' _ (type replaces; Ctrl-U clears)' : ''}';
  }

  String _url(String id, bool focused) {
    final url = (providers[id] as Map?)?['base_url'] as String? ?? '';
    return '  Base URL: ${url.isEmpty ? '(default: ${_descriptor(id)?.baseUrl ?? 'none'})' : url}${focused ? '_' : ''}';
  }

  String _editText(String old, InputEvent event) => switch (event) {
        CharInput(:final text) ||
        PasteInput(:final text) =>
          old + text.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), ''),
        ControlKey(code: ControlCode.backspace) ||
        EditingKey(action: EditingAction.delete) =>
          old.isEmpty
              ? old
              : String.fromCharCodes(old.runes.toList()..removeLast()),
        EditingKey(
          action: EditingAction.killToStart || EditingAction.killToEnd
        ) =>
          '',
        _ => old,
      };
}
