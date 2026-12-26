import 'input_event.dart';
import 'rect.dart';

/// Navigation for a list drawn inside a dialog. Hit testing uses the last
/// painted rows so headers, scroll offsets and resizes can't select a neighbor.
final class DialogList {
  final _hits = <int, int>{};
  Rect _frame = Rect.empty;
  int _page = 1;
  int _offset = 0;
  bool _moreBelow = false;

  void reset() {
    _offset = 0;
    _moreBelow = false;
  }

  void begin(Rect frame, int page) {
    _frame = frame;
    _page = page < 1 ? 1 : page;
    _hits.clear();
  }

  /// Return the first visible display row, keeping the highlight on screen.
  int first(int selected, int length) {
    if (selected < _offset) _offset = selected;
    if (selected >= _offset + _page) _offset = selected - _page + 1;
    _offset = _offset.clamp(0, length > _page ? length - _page : 0);
    _moreBelow = _offset + _page < length;
    return _offset;
  }

  /// [row] is relative to the frame including the top border.
  void mark(int row, int index) => _hits[_frame.row + row] = index;
  int? hit(MouseEvent event) => event.action == MouseAction.press &&
          _frame.containsCell(event.row, event.col) &&
          event.col > _frame.col &&
          event.col < _frame.right
      ? _hits[event.row]
      : null;

  int? move(InputEvent event, int selected, int length) {
    if (event is EditingKey) {
      if (event.action == EditingAction.home) return 0;
      if (event.action == EditingAction.end) return length > 0 ? length - 1 : 0;
    }
    final delta = switch (event) {
      ArrowKey(direction: ArrowDirection.up) => -1,
      ArrowKey(direction: ArrowDirection.down) => 1,
      ArrowKey(direction: ArrowDirection.pageUp) => -_page,
      ArrowKey(direction: ArrowDirection.pageDown) => _page,
      ScrollEvent(:final up) => up ? -1 : 1,
      _ => null,
    };
    return delta == null
        ? null
        : (selected + delta).clamp(0, length > 0 ? length - 1 : 0);
  }

  String position(int selected, int count) => count == 0
      ? '0/0'
      : '${_offset > 0 ? '↑ ' : ''}${selected + 1}/$count${_moreBelow ? ' ↓' : ''}';

  static String? filter(InputEvent event, String query) => switch (event) {
        CharInput(:final text) ||
        PasteInput(:final text) =>
          query + text.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), ''),
        ControlKey(code: ControlCode.backspace) => query.isEmpty
            ? ''
            : String.fromCharCodes(query.runes.toList()..removeLast()),
        EditingKey(action: EditingAction.killToStart) => '',
        _ => null,
      };
}
