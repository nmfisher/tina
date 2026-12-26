import '../tina_console.dart';

/// One row of a [ListPicker]: a label plus an optional dim detail carried
/// on the same line (a timestamp prefix, for example).
final class ListPickerItem {
  const ListPickerItem(this.label, {this.detail});

  /// Main text, clipped to the dialog width by the picker.
  final String label;

  /// Optional leading detail rendered dim before the label.
  final String? detail;
}

/// A minimal modal list picker: title, focus-marked rows, Enter selects,
/// Escape clears the filter, then cancels. The caller owns ordering
/// and numbering. Driven by an injectable [readEvent] like the other
/// overlays, so tests can drive it headlessly.
Future<int?> runListPickerOverlay({
  required Screen screen,
  required String title,
  required List<ListPickerItem> items,
  required Future<InputEvent> Function() readEvent,
  String? contextLine,
  String footer = '↑↓ move · Enter select · Esc cancel',
  String? accent,
}) async {
  if (items.isEmpty) return null;
  return _ListPicker(
    screen: screen,
    title: title,
    items: items,
    readEvent: readEvent,
    contextLine: contextLine,
    footer: footer,
    accent: accent,
  ).run();
}

class _ListPicker {
  _ListPicker({
    required Screen screen,
    required String title,
    required List<ListPickerItem> items,
    required Future<InputEvent> Function() readEvent,
    required this.contextLine,
    required this.footer,
    required this.accent,
  })  : _screen = screen,
        _title = title,
        _items = items,
        _readEvent = readEvent;

  final Screen _screen;
  final String _title;
  final List<ListPickerItem> _items;
  final Future<InputEvent> Function() _readEvent;
  final String? contextLine;
  final String footer;
  final String? accent;

  static const _focusMark = '▸';

  late OverlayRegion _overlay;
  late Rect _rect;
  int _focus = 0;
  final _list = DialogList();
  String _query = '';
  late List<int> _matches = List.generate(_items.length, (i) => i);
  int _beforeSearch = 0;
  bool _open = false;
  int? _selected;

  void repaint() {
    if (_open) _render();
  }

  Future<int?> run() async {
    _overlay = OverlayRegion(_screen, Rect.empty);
    final cursor = _screen.claimCursor();
    _open = true;
    try {
      _render();
      while (true) {
        final ev = await _readEvent();
        if (ev is EscapeKey && _query.isNotEmpty) {
          _filter('');
          _render();
          continue;
        }
        if (ev is EscapeKey ||
            (ev is ControlKey && ev.code == ControlCode.ctrlC)) return null;
        if (_dispatch(ev)) return _selected;
        _render();
      }
    } finally {
      _open = false;
      _overlay.hide();
      _overlay.dispose();
      cursor.release();
    }
  }

  void _filter(String query) {
    if (_query.isEmpty) _beforeSearch = _focus;
    _query = query;
    final words = query.trim().toLowerCase().split(RegExp(r'\s+'));
    _matches = [
      for (var i = 0; i < _items.length; i++)
        if (words.every('${_items[i].label} ${_items[i].detail ?? ''}'
            .toLowerCase()
            .contains))
          i
    ];
    _focus = query.isEmpty ? _beforeSearch : 0;
    _list.reset();
  }

  bool _dispatch(InputEvent ev) {
    if (ev is ControlKey && ev.code == ControlCode.enter) {
      if (_matches.isEmpty) return false;
      _selected = _matches[_focus];
      return true;
    }
    if (ev is MouseEvent) {
      final hit = _list.hit(ev);
      if (hit == _focus) {
        _selected = _matches[_focus];
        return true;
      }
      if (hit != null) _focus = hit;
    } else if (DialogList.filter(ev, _query) case final text?) {
      _filter(text);
    } else {
      _focus = _list.move(ev, _focus, _matches.length) ?? _focus;
    }
    return false;
  }

  void _render() {
    final area = dialogArea(_screen.layout);
    final width = area.width < 56 ? area.width : (area.width - 8).clamp(0, 76);
    final height = (area.height * 2 ~/ 3)
        .clamp(area.height < 12 ? area.height : 12, area.height);
    _rect = Rect(
      row: area.row + (area.height - height) ~/ 2,
      col: area.col + (area.width - width) ~/ 2,
      width: width,
      height: height,
    );
    final inner = (width - 4).clamp(0, width);
    final context = contextLine != null && height >= 6;
    final search = height >= (context ? 7 : 6);
    final page = (height - 4 - (context ? 1 : 0) - (search ? 1 : 0))
        .clamp(1, _items.length);
    _list.begin(_rect, page);
    final first = _list.first(_focus, _matches.length);
    final body = [
      if (context) clipToVisibleColumns(contextLine!, inner),
      if (search) _query.isEmpty ? _dim('Type to filter') : 'Find: $_query',
      if (_matches.isEmpty) 'No matches',
    ];
    for (var i = first; i < first + page && i < _matches.length; i++) {
      _list.mark(body.length + 1, i);
      final item = _items[_matches[i]];
      final detail = item.detail == null ? '' : '${_dim(item.detail!)}  ';
      final text = clipToVisibleColumns(
          '$detail${item.label}', (inner - 4).clamp(0, inner));
      body.add(
          i == _focus ? '  $_focusMark ${_accentText(text)}' : '    $text');
    }
    final keys = _query.isEmpty && visibleWidth(footer) <= inner
        ? footer
        : navigationHints(inner,
            action: _matches.isEmpty ? '' : 'Enter select',
            back: _query.isEmpty ? 'cancel' : 'clear',
            extra: ['↑↓ move', 'PgUp/PgDn']);
    _overlay.update(
        bounds: _rect,
        lines: dialogBoxLines(
            width: width,
            height: height,
            title: '$_title · ${_list.position(_focus, _matches.length)}',
            body: body,
            footer: keys,
            paint: _paint));
  }

  String _paint(String s) => accent == null ? s : _screen.colorize(accent!, s);

  String _dim(String s) => _screen.colorize(_screen.theme.chat.dim, s);
  String _accentText(String s) => _screen.colorize(accent ?? 'cyan', s);
}
