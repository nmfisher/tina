import 'package:fuzzy_ranker/fuzzy_ranker.dart';
import 'input_display.dart';
import 'dialog_layout.dart';
import 'rect.dart';
import 'region.dart';
import 'screen.dart';
import 'term_width.dart';

/// Optional presentation metadata. It never becomes part of accepted text.
abstract interface class CompletionDescriptions {
  String? descriptionFor(String result);
}

/// Popup completion menu opened by typing `@` at a word boundary.
///
/// Owns an [OverlayRegion] positioned just above the input region (so it
/// grows upward into the chat area instead of through the bottom border).
/// Query lookups are async; concurrent typing produces newer generations
/// that supersede in-flight ones.
class CompletionPicker {
  final Screen _screen;
  late OverlayRegion _overlay;

  /// Source of completion suggestions.
  CompletionProvider? provider;

  /// Character code that opens the picker (default `@` = 0x40).
  final int trigger;

  /// Maximum visible rows. Navigation covers every result, scrolling the
  /// viewport to keep the selected item visible, including on small terminals.
  final int maxRows;

  /// Reported to the LineEditor's `onError` if provider throws.
  void Function(Object error, StackTrace stack)? onError;

  /// Decides whether typing [trigger] should open the picker, given the
  /// pre-insert buffer/cursor. Defaults to [_atWordBoundary] (the `@` rule:
  /// start of line or after whitespace). A `/` picker overrides it to open only
  /// at the start of an empty line.
  final bool Function(String buffer, int cursor) shouldOpen;

  /// When true (the `@` default), the accepted text is prefixed with the trigger
  /// char (results store the bare value, e.g. a file path). When false, results
  /// already include their own sigil (e.g. `/help`) so the trigger isn't added.
  final bool prependTriggerOnAccept;

  /// Appended to the accepted text — e.g. a trailing space so a completed
  /// command is ready to receive arguments.
  final String acceptSuffix;

  /// Prepended to the accepted text. The anchor sits one character before
  /// the word being completed (on the `!` for a bang line's command word,
  /// on the word separator for later words); a picker that does not
  /// re-supply that character through its results restores it here.
  String acceptPrefix;

  bool _active = false;
  bool _loading = false;
  int _anchor = -1;
  List<String> _results = const [];
  String? _resultsQuery;
  int _selected = 0;
  int _scroll = 0;
  int _page = 1;

  void page({required bool down}) {
    if (!_active || _results.isEmpty) return;
    _selected =
        (_selected + (down ? _page : -_page)).clamp(0, _results.length - 1);
    _render();
  }

  int _queryGen = 0;

  CompletionPicker(
    this._screen, {
    this.provider,
    this.onError,
    this.trigger = 0x40,
    this.maxRows = 8,
    this.prependTriggerOnAccept = true,
    this.acceptSuffix = '',
    this.acceptPrefix = '',
    bool Function(String, int)? shouldOpen,
  }) : shouldOpen = shouldOpen ?? _atWordBoundary {
    _overlay = OverlayRegion(_screen, Rect.empty);
  }

  /// The `/`-command picker: opens only at the start of an empty line, accepts
  /// the result verbatim (results already carry the slash) plus a trailing
  /// space so a completed command is ready to receive arguments. Used by the
  /// [LineEditor] command palette and its tests.
  factory CompletionPicker.commandPicker(
    Screen screen, {
    CompletionProvider? provider,
    void Function(Object error, StackTrace stack)? onError,
  }) =>
      CompletionPicker(
        screen,
        trigger: 0x2f,
        shouldOpen: (buffer, cursor) => buffer.isEmpty && cursor == 0,
        prependTriggerOnAccept: false,
        acceptSuffix: ' ',
        maxRows: 9,
        provider: provider,
        onError: onError,
      );

  bool get isActive => _active;
  int get anchor => _anchor;

  bool shouldTrigger(int charCode, String buffer, int cursor) {
    if (charCode != trigger) return false;
    if (_active) return false;
    if (provider == null) return false;
    return shouldOpen(buffer, cursor);
  }

  void open(int anchor) {
    _active = true;
    _anchor = anchor;
    _selected = 0;
    _scroll = 0;
    _results = const [];
    _resultsQuery = null;
    _loading = true;
    _render();
  }

  void closeState() {
    if (!_active) return;
    _active = false;
    _loading = false;
    _anchor = -1;
    _results = const [];
    _resultsQuery = null;
    _selected = 0;
    _scroll = 0;
    _queryGen++;
    _overlay.hide();
  }

  void reset() => closeState();

  String queryFromBuffer(String buffer, int cursor) {
    if (!_active || _anchor < 0) return '';
    if (cursor <= _anchor + 1) return '';
    return buffer.substring(_anchor + 1, cursor);
  }

  Future<bool> refresh(String buffer, int cursor) async {
    final prov = provider;
    if (!_active || prov == null) return false;
    final gen = ++_queryGen;
    final query = queryFromBuffer(buffer, cursor);
    List<String> results;
    try {
      results = await prov.complete(query);
    } catch (e, st) {
      onError?.call(e, st);
      results = const [];
    }
    if (gen != _queryGen || !_active) return false;
    final changed = _resultsQuery != query;
    _results = results;
    _resultsQuery = query;
    _loading = false;
    if (changed || _selected >= _results.length) {
      _selected = 0;
      _scroll = 0;
    }
    _render();
    return true;
  }

  void navigateUp() {
    if (!_active || _results.isEmpty) return;
    final n = _results.length;
    _selected = (_selected - 1 + n) % n;
    _render();
  }

  void navigateDown() {
    if (!_active || _results.isEmpty) return;
    final n = _results.length;
    _selected = (_selected + 1) % n;
    _render();
  }

  /// Returns the replacement spec, or null if nothing to accept.
  ({int start, int end, String text})? accept(String buffer, int cursor) {
    // Typing can overtake an asynchronous refresh. Never replace the current
    // input with a selection belonging to an older query (e.g. /exit with
    // /explore from the initial / listing).
    if (!_active ||
        _results.isEmpty ||
        _resultsQuery != queryFromBuffer(buffer, cursor)) return null;
    final pick = _results[_selected];
    final core =
        prependTriggerOnAccept ? '${String.fromCharCode(trigger)}$pick' : pick;
    return (
      start: _anchor,
      end: cursor,
      text: '$acceptPrefix$core$acceptSuffix'
    );
  }

  void dispose() {
    _overlay.dispose();
  }

  // -- Rendering ----------------------------------------------------------

  void _render() {
    if (!_active) return;
    final layout = _screen.layout;
    // Picker bottom = the row just above the input, skipping the
    // separator border in split mode. Picker top = bottom - h + 1, capped
    // so it never reaches above the top border / row 0.
    final inputRow = _screen.input.bounds.row;
    // Picker sits just above the input row, always inside the chat box.
    final bottomRow = inputRow - 1;
    final ceiling = layout.chat.row;
    final wanted = _visibleCount().clamp(1, maxRows);
    final maxH = bottomRow - ceiling + 1;
    final footer = maxH >= 2;
    _page = wanted.clamp(1, maxH > 1 ? maxH - 1 : 1);
    final h = maxH < 1 ? 0 : _page + (footer ? 1 : 0);
    if (h <= 0) {
      _overlay.hide();
      return;
    }
    if (_selected < _scroll) _scroll = _selected;
    if (_selected >= _scroll + _page) _scroll = _selected - _page + 1;
    _scroll =
        _scroll.clamp(0, (_results.length - _page).clamp(0, _results.length));
    final topRow = bottomRow - h + 1;
    _overlay.update(
      bounds: Rect(
        row: topRow,
        col: _screen.input.bounds.col,
        width: _screen.input.bounds.width,
        height: h,
      ),
      lines: [
        ..._lines(_page),
        if (footer) _hints(),
      ],
    );
  }

  String _hints() {
    final command = trigger == 0x2f;
    final width = _screen.input.bounds.width;
    final count =
        _results.length > _page ? '${_selected + 1}/${_results.length}' : '';
    return navigationHints(width,
        action: _results.isEmpty
            ? ''
            : command
                ? 'Enter run'
                : 'Enter insert',
        back: 'close',
        extra: [
          if (command && _results.isNotEmpty) 'Tab insert',
          if (_results.length > 1) '↑↓ move',
          if (count.isNotEmpty) count,
          if (count.isNotEmpty) 'PgUp/PgDn',
        ]);
  }

  int _visibleCount() {
    if (_loading && _results.isEmpty) return 1;
    if (_results.isEmpty) return 1;
    return _results.length > maxRows ? maxRows : _results.length;
  }

  List<String> _lines(int height) {
    final useColor = _screen.ansi.useColor;
    String dim(String s) =>
        useColor ? _screen.colorize(_screen.theme.completion.dim, s) : s;
    String hi(String s) =>
        useColor ? _screen.colorize(_screen.theme.completion.selected, s) : s;
    if (_loading && _results.isEmpty) return [dim('  (loading…)')];
    if (_results.isEmpty) return [dim('  (no matches)')];

    final visible = _results.skip(_scroll).take(height);
    final maxLen =
        (_screen.input.bounds.width - 2).clamp(0, _screen.layout.width);
    final descriptions = provider;
    final column = visible
        .fold<int>(0, (n, item) => plainWidth(item) > n ? plainWidth(item) : n)
        .clamp(0, 24);
    final lines = <String>[];
    var i = _scroll;
    for (final entry in visible) {
      final display = inputDisplayText(entry
          .replaceAll('\n', r'\n')
          .replaceAll('\r', r'\r')
          .replaceAll('\t', r'\t'));
      var shown = display;
      if (trigger == 0x2f) {
        shown = clipDialogText(display, maxLen);
        if (descriptions is CompletionDescriptions && maxLen - column >= 14) {
          final hint =
              (descriptions as CompletionDescriptions).descriptionFor(entry);
          final pad = column - plainWidth(display);
          if (hint != null && pad >= 0) {
            shown =
                '$display${' ' * (pad + 2)}${clipDialogText(hint, maxLen - column - 2)}';
          }
        }
      } else if (maxLen > 0 && plainWidth(display) > maxLen) {
        final runes = display.runes.toList();
        var start = runes.length;
        var columns = 1; // leading ellipsis
        while (start > 0 && columns + runeWidth(runes[start - 1]) <= maxLen) {
          columns += runeWidth(runes[--start]);
        }
        shown = '…${String.fromCharCodes(runes.skip(start))}';
      }
      lines.add(i == _selected ? hi('› $shown') : dim('  $shown'));
      i++;
    }
    return lines;
  }

  static bool _atWordBoundary(String buffer, int cursor) {
    if (cursor == 0) return true;
    final prev = buffer.codeUnitAt(cursor - 1);
    return prev == 0x20 || prev == 0x09;
  }
}
