import '../tina_console.dart';
import 'input_display.dart';

/// The opencode-style model picker: a type-to-filter search field pinned at
/// the top, and the models grouped under colored provider headers below.
///
/// [modelRefs] are `"provider/model"` strings in registry order; the groups
/// follow the first appearance of each provider. [recentRefs] (most recent
/// first) get a dedicated "Recent" group above the provider groups — the
/// one-or-two-arrows-away quick access for frequently used models. The
/// Recent group shows only while the query is empty.
///
/// Typing filters case-insensitively against the full `provider/model` ref
/// and the provider display name; empty groups hide. Focus moves over model
/// rows only (headers are skipped), so arrow order matches the visible order.
/// Returns the selected ref, or null on Escape / Ctrl-C.
///
/// Driven by [LineEditor.openInputSession] like the other overlays; [readEvent] is
/// injectable for tests.
Future<String?> runModelSearchOverlay({
  required Screen screen,
  required LineEditor editor,
  required List<String> modelRefs,
  required Map<String, String> providerNames,
  String title = 'Select model',
  List<String> recentRefs = const [],
  Future<InputEvent> Function()? readEvent,
  String? accent,
}) async {
  final input = readEvent == null ? editor.openInputSession(mouse: true) : null;
  try {
    return await ModelSearchPicker(
            screen: screen,
            modelRefs: modelRefs,
            providerNames: providerNames,
            title: title,
            recentRefs: recentRefs,
            readEvent: readEvent ?? input!.read,
            accent: accent)
        .run();
  } finally {
    input?.dispose();
  }
}

/// One provider group in the unfiltered list.
class _Group {
  final String providerId;
  final List<String> refs;
  _Group(this.providerId, this.refs);
}

/// The original searchable model picker, shared by conversation and settings
/// surfaces. [repaint] reflows the open picker after a terminal resize.
class ModelSearchPicker {
  ModelSearchPicker({
    required Screen screen,
    required List<String> modelRefs,
    required Map<String, String> providerNames,
    required Future<InputEvent> Function() readEvent,
    String title = 'Select model',
    List<String> recentRefs = const [],
    Map<String, String> modelNames = const {},
    String? accent,
    Rect Function()? bounds,
    String Function()? contextLine,
  })  : _screen = screen,
        _modelRefs = modelRefs,
        _providerNames = providerNames,
        _title = title,
        _recentRefs = recentRefs,
        _modelNames = modelNames,
        _readEvent = readEvent,
        _accent = accent,
        _bounds = bounds,
        _contextLine = contextLine;

  final Map<String, String> _modelNames;
  bool _open = false;
  void repaint() {
    if (_open) _render();
  }

  final Screen _screen;
  final List<String> _modelRefs;
  final Map<String, String> _providerNames;
  final String _title;
  final List<String> _recentRefs;
  final Future<InputEvent> Function() _readEvent;
  final String? _accent;
  final Rect Function()? _bounds;
  final String Function()? _contextLine;

  late final OverlayRegion _overlay;
  late Rect _rect;

  String _query = '';
  int _beforeSearch = 0;
  int _focus = 0; // index into the filtered model refs
  String? _selected;
  final _list = DialogList();

  /// The filtered refs in display order (Recent group first when the query is
  /// empty, provider groups otherwise).
  late List<String> _filtered;

  /// Provider groups over the unfiltered refs — the source of header colors
  /// and the provider order, kept stable while filtering hides groups.
  late final List<_Group> _allGroups;

  /// recentRefs ∩ available, MRU order. Only rendered while the query is
  /// empty; its refs also stay under their provider groups.
  late final List<String> _recent;

  static const _focusMark = '▸';

  Future<String?> run() async {
    final available = _modelRefs.toSet();
    _recent =
        _recentRefs.where(available.contains).toSet().toList(growable: false);
    final groups = <String, List<String>>{};
    for (final ref in _modelRefs) {
      final slash = ref.indexOf('/');
      final pid = slash <= 0 ? ref : ref.substring(0, slash);
      groups.putIfAbsent(pid, () => []).add(ref);
    }
    _allGroups = [for (final e in groups.entries) _Group(e.key, e.value)];
    _filtered = _computeFiltered();

    _overlay = OverlayRegion(_screen, Rect.empty);
    final cursor = _screen.claimCursor();
    _open = true;
    try {
      _render();
      while (true) {
        final ev = await _readEvent();
        if (ev is EscapeKey && _query.isNotEmpty) {
          _query = '';
          _refilter();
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

  List<String> _computeFiltered() {
    if (_query.isEmpty) {
      return [..._recent, ..._modelRefs];
    }
    final q = _query.toLowerCase();
    bool matches(String ref, String providerId) =>
        ref.toLowerCase().contains(q) ||
        (_modelNames[ref] ?? '').toLowerCase().contains(q) ||
        (_providerNames[providerId] ?? providerId).toLowerCase().contains(q);
    return [
      for (final g in _allGroups)
        for (final ref in g.refs)
          if (matches(ref, g.providerId)) ref,
    ];
  }

  String _providerOf(String ref) {
    final slash = ref.indexOf('/');
    return slash <= 0 ? ref : ref.substring(0, slash);
  }

  String _displayName(String providerId) {
    final name = _providerNames[providerId] ?? providerId;
    return name.isEmpty
        ? providerId
        : name[0].toUpperCase() + name.substring(1);
  }

  // -- Dispatch ---------------------------------------------------------------

  /// Returns true when the user made a selection.
  bool _dispatch(InputEvent ev) {
    if (ev is MouseEvent) {
      final hit = _list.hit(ev);
      if (hit == null) return false;
      if (hit == _focus) {
        _selected = _filtered[hit];
        return true;
      }
      _focus = hit;
      return false;
    }
    if (ev is ScrollEvent ||
        ev is ArrowKey ||
        ev is EditingKey &&
            (ev.action == EditingAction.home ||
                ev.action == EditingAction.end)) {
      _focus = _list.move(ev, _focus, _filtered.length) ?? _focus;
      return false;
    }
    if (_query.isEmpty) _beforeSearch = _focus;
    // The search field swallows text first: typing refines the filter.
    if (ev is CharInput) {
      _query += inputDisplayText(ev.text);
      _refilter();
      return false;
    }
    if (ev is PasteInput) {
      _query += inputDisplayText(ev.text).trim();
      _refilter();
      return false;
    }
    if (ev is ControlKey) {
      switch (ev.code) {
        case ControlCode.backspace:
          if (_query.isNotEmpty) {
            _query = String.fromCharCodes(_query.runes.toList()..removeLast());
            _refilter();
          }
          return false;
        case ControlCode.enter:
          if (_filtered.isEmpty) return false;
          _selected = _filtered[_focus];
          return true;
        default:
          break;
      }
    }
    if (ev is EditingKey && ev.action == EditingAction.killToStart) {
      _query = '';
      _refilter();
      return false;
    }
    return false;
  }

  void _refilter() {
    _filtered = _computeFiltered();
    _focus = _query.isEmpty ? _beforeSearch : 0;
    _list.reset();
  }

  String get _hints => navigationHints(_rect.width - 4,
      action: _filtered.isEmpty ? '' : 'Enter select',
      back: _query.isEmpty ? 'back' : 'clear',
      extra: ['↑↓ move', if (_filtered.length > _visibleRows) 'PgUp/PgDn']);

  int get _visibleRows =>
      (_rect.height - 6 - (_contextLine == null ? 0 : 1)).clamp(1, 1 << 30);

  // -- Render -----------------------------------------------------------------

  void _render() {
    final area = dialogArea(_screen.layout);
    final w = (area.width - 8).clamp(0, 76);
    final preferred = _bounds?.call();
    final width = preferred?.width ?? (area.width < 56 ? area.width : w);
    final height = preferred?.height ??
        (area.height * 2 ~/ 3)
            .clamp(area.height < 12 ? area.height : 12, area.height);
    _rect = preferred ??
        Rect(
          row: area.row + (area.height - height) ~/ 2,
          col: area.col + (area.width - width) ~/ 2,
          width: width,
          height: height,
        );
    _list.begin(_rect, _visibleRows);
    if (_contextLine != null && height < 8 && height >= 4 && width >= 4) {
      final body = [
        if (height >= 7) _contextLine!(),
        if (height >= 6) '/ ${_query.isEmpty ? 'filter models…' : _query}▌',
        if (_filtered.isEmpty)
          '(no models match)'
        else
          '▸ ${_filtered[_focus]}',
      ];
      if (_filtered.isNotEmpty) _list.mark(body.length, _focus);
      _overlay.update(
          bounds: _rect,
          lines: dialogBoxLines(
              width: width,
              height: height,
              title: _title,
              body: body,
              footer: _hints,
              paint: _paint));
      return;
    }
    if (height < 7) {
      final lines = [
        _title,
        if (_contextLine != null && height >= 5) _contextLine!(),
        '/ $_query▌',
        if (_filtered.isEmpty)
          '(no models match)'
        else
          '▸ ${_filtered[_focus]}',
        _hints,
      ];
      _overlay.update(
          bounds: _rect,
          lines: lines
              .take(height)
              .map((line) => clipToVisibleColumns(line, width))
              .toList());
      return;
    }
    final body = _body();
    _overlay.update(
        bounds: _rect,
        lines: dialogBoxLines(
          width: _rect.width,
          height: _rect.height,
          title: _query.isEmpty
              ? '$_title · ${_list.position(_focus, _filtered.length)}'
              : '$_title — ${_filtered.length} match'
                  '${_filtered.length == 1 ? '' : 'es'}',
          body: body,
          footer: _hints,
          paint: _paint,
        ));
  }

  /// Colorize [s] with the active (focus) border color — when an [accent] is
  /// set, the whole frame is tinted so the modal reads as the single blue
  /// panel.
  String _paint(String s) {
    final accent = _accent; // local copy so the null check promotes
    return accent == null ? s : _screen.colorize(accent, s);
  }

  String _dim(String s) => _screen.colorize(_screen.theme.chat.dim, s);

  /// The cursor + focused-model highlight color: the accent when one is set,
  /// cyan otherwise.
  String get _accentColor => _accent ?? 'cyan';

  /// Header color: one shared color (the modal's accent) for every provider
  /// header — the grouping already carries the structure, a per-provider
  /// palette just adds noise.
  String get _headerColor => _accentColor;

  /// The search field: a dim `/` prompt, the query, and an accent block
  /// cursor — one visual unit with the rule beneath it, reading as a text
  /// input rather than a labeled line above an unrelated divider. An empty
  /// query shows a dim placeholder instead of a dangling cursor.
  List<String> _searchField(int innerW) {
    final budget = (innerW - 8).clamp(1, 1 << 30);
    final q = String.fromCharCodes(
        _query.runes.toList().reversed.take(budget).toList().reversed);
    final prompt = '  ${_dim('/')} ';
    final text = _query.isEmpty
        ? '${_dim('filter models…')}${_screen.colorize(_accentColor, '▌')}'
        : '$q${_screen.colorize(_accentColor, '▌')}';
    return ['$prompt$text', _dim('  ${'─' * (innerW - 4).clamp(0, 1 << 30)}')];
  }

  List<String> _body() {
    final innerW = _rect.width - 4;
    // Body rows boxLines puts inside the frame (it adds the blank + footer
    // rows itself): height minus top border, footer row, blank row, bottom
    // border.
    final contentRows = _rect.height - 4;

    if (_filtered.isEmpty) {
      return [
        if (_contextLine != null) _contextLine!(),
        ..._searchField(innerW),
        '  ${_dim('(no models match)')}'
      ];
    }
    if (_focus >= _filtered.length) _focus = _filtered.length - 1;
    if (_focus < 0) _focus = 0;

    final lines = [
      if (_contextLine != null) _contextLine!(),
      ..._searchField(innerW)
    ];
    lines.addAll(_fitRows(contentRows - lines.length));
    return lines;
  }

  /// Keep the selected model visible, counting provider headings against the
  /// same row budget. The footer and border always stay inside the frame.
  List<String> _fitRows(int cap) {
    if (cap <= 0) return [];
    final rows = <String>[];
    final recentLen = _query.isEmpty ? _recent.length : 0;
    final indices = <int, int>{};
    var focusedRow = 0;
    String? previous;
    for (var i = 0; i < _filtered.length; i++) {
      final ref = _filtered[i];
      final key = i < recentLen ? '__recent__' : _providerOf(ref);
      if (key != previous && cap > 1) {
        rows.add(key == '__recent__'
            ? '  ${_screen.colorize(_headerColor, 'Recent')}'
            : '  ${_screen.colorize(_headerColor, _displayName(key))}'
                '${_dim(' (${_groupCount(key)})')}');
        previous = key;
      }
      final slash = ref.indexOf('/');
      final modelId = slash <= 0 ? ref : ref.substring(slash + 1);
      indices[rows.length] = i;
      if (i == _focus) focusedRow = rows.length;
      rows.add(i == _focus
          ? '  $_focusMark ${_screen.colorize(_accentColor, modelId)}'
          : '    $modelId');
    }
    final offset = _list.first(focusedRow, rows.length);
    final start = _contextLine == null ? 3 : 4;
    for (var i = 0; i < cap; i++) {
      if (indices[offset + i] case final index?) _list.mark(start + i, index);
    }
    return rows.skip(offset).take(cap).toList();
  }

  /// The count shown next to a header: the full group size when unfiltered,
  /// the matched count when filtering.
  int _groupCount(String providerId) {
    if (_query.isEmpty) {
      return _allGroups
          .firstWhere((g) => g.providerId == providerId)
          .refs
          .length;
    }
    return _filtered.where((r) => _providerOf(r) == providerId).length;
  }
}
