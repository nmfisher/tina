import 'ansi_wrap.dart' show visibleWidth;
import 'dialog_layout.dart';
import 'focusable.dart';
import 'input_event.dart';
import 'menu.dart';
import 'rect.dart';
import 'region.dart';
import 'screen.dart';

/// Interactive desktop-style menu bar.
///
/// Renders menu labels on the top row of the terminal. Owns an [OverlayRegion]
/// for the dropdown panel. Routes arrow keys, Enter, and Esc when active.
///
/// Usage: construct with a [Screen] and a list of [Menu]s, then set via
/// `editor.menuBar = menuBar`. The editor calls [handleEvent] before its own
/// dispatch; when the menu bar is active it consumes all navigation keys.
class MenuBar implements Focusable {
  final Screen _screen;
  final List<Menu> _menus;
  late final OverlayRegion _dropdown;

  // Navigation state.
  bool _active = false; // bar has focus
  bool _open = false; // a dropdown is expanded
  ScreenCursor? _cursor;
  int _selectedMenu = 0; // index into _menus
  int _selectedItem = 0; // index into current menu's items

  /// Invoked when the bar is activated via F10/Alt+letter so the host can
  /// make the menu the focused panel (syncing the focus tint/routing).
  void Function()? onRequestFocus;

  // Precomputed label positions: the column where each menu label starts.
  List<int> _labelStarts = [];

  MenuBar(this._screen, this._menus) {
    _dropdown = OverlayRegion(_screen, Rect.empty);
    _computeLabelStarts();
  }

  bool get isOpen => _open;
  int _page = 1;
  bool get isActive => _active || _open;

  // -- Focusable ---------------------------------------------------------
  //
  // Focus reuses activate()/deactivate(): focusing the bar via the ring
  // highlights it (active, no dropdown). In that state the bar is *not*
  // modal — Tab cycles the ring, text/Ctrl-keys fall through to the editor,
  // and down-arrow or Enter opens a dropdown. Only with a dropdown open
  // (_open) does the bar consume everything (modal navigation).

  @override
  bool get hasFocus => _active;

  @override
  bool get canFocus => _menus.isNotEmpty && _screen.layout.hasMenuBar;

  @override
  Rect get bounds {
    if (!_screen.layout.hasMenuBar) return Rect.empty;
    final row = _screen.layout.menuTopBorderRow;
    if (row < 0) return Rect.empty;
    // The menu occupies its full 3-row bordered box (rows 0–2).
    return Rect(row: row, col: 0, width: _screen.layout.width, height: 3);
  }

  @override
  void focus() {
    activate();
    _screen.focusFrame(FrameBox.menu);
  }

  @override
  void blur() {
    deactivate();
    // Tint cleared by the new focus's focusFrame().
  }

  @override
  void highlight() => _screen.highlightFrame(FrameBox.menu);

  @override
  void unhighlight() => _screen.highlightFrame(null);

  // -- Public API ----------------------------------------------------------

  /// Attempt to handle an [InputEvent]. Returns `true` if the event was
  /// consumed by the menu bar (meaning the caller should NOT process it).
  bool handleEvent(InputEvent event) {
    // No menu strip in the layout → never intercept input. The bar may still
    // be constructed and wired to the editor (so the host can bring it back by
    // giving the layout a menu row), but until then it must be fully inert —
    // otherwise Alt+letter / F10 would pop a dropdown over the panels that now
    // own those rows. Mirrors the hasMenuBar guards on render/canFocus/bounds.
    if (!_screen.layout.hasMenuBar) return false;
    if (!_active && !_open) {
      // Inactive — check for Alt+letter or F10 to activate.
      if (event is AltKey) {
        final idx = _menus.indexWhere((m) => m.shortcut == event.letter);
        if (idx >= 0) {
          onRequestFocus?.call(); // sync focus before activating
          _selectedMenu = idx;
          _active = true;
          _open = true;
          _selectedItem = _firstSelectableItem(idx);
          _renderBar();
          _renderDropdown();
          return true;
        }
        return false;
      }
      if (event is FunctionKey && event.code == FunctionKeyCode.f10) {
        onRequestFocus?.call(); // sync focus before activating
        activate();
        return true;
      }
      // Esc no longer activates the bar — it returns focus to chat. Activate
      // via Alt+letter, F10, or the focus ring (Ctrl+G / Tab) instead.
      return false;
    }

    // Active state — consume all navigation keys.
    switch (event) {
      case MouseEvent():
      case ScrollEvent():
        return false; // the wheel scrolls the chat, never the menu bar.
      case EscapeKey():
        if (_open) {
          _open = false;
          _dropdown.hide();
          _renderBar();
        } else {
          deactivate();
        }
        return true;

      case ArrowKey(:final direction):
        // Ctrl+arrows are panel spatial-navigation (FocusManager). Only grab
        // them when a dropdown is actually open; otherwise let them fall
        // through so the user can steer away from the menu.
        if (event.hasCtrl) return _open;
        switch (direction) {
          case ArrowDirection.left:
            _moveMenu(-1);
            return true;
          case ArrowDirection.right:
            _moveMenu(1);
            return true;
          case ArrowDirection.down:
            if (!_open) {
              _open = true;
              _selectedItem = _firstSelectableItem(_selectedMenu);
              _renderBar();
              _renderDropdown();
            } else {
              _moveItem(1);
            }
            return true;
          case ArrowDirection.up:
            if (_open) _moveItem(-1);
            return true;
          case ArrowDirection.pageUp:
          case ArrowDirection.pageDown:
            if (_open)
              _jump(direction == ArrowDirection.pageUp ? -_page : _page);
            return true;
        }

      case ControlKey(:final code):
        if (code == ControlCode.enter) {
          if (_open) {
            _activateSelectedItem();
          } else {
            _open = true;
            _selectedItem = _firstSelectableItem(_selectedMenu);
            _renderBar();
            _renderDropdown();
          }
          return true;
        }
        // With no dropdown open, let Tab / Ctrl+keys fall through — Tab cycles
        // the focus ring, Ctrl+G exits, etc. Eat them only when modal.
        return _open;

      case AltKey(:final letter):
        // Alt+letter while active — switch to that menu.
        final idx = _menus.indexWhere((m) => m.shortcut == letter);
        if (idx >= 0) {
          _selectedMenu = idx;
          _open = true;
          _selectedItem = _firstSelectableItem(idx);
          _renderBar();
          _renderDropdown();
        }
        return true;

      case FunctionKey(:final code):
        if (code == FunctionKeyCode.f10) {
          deactivate();
          return true;
        }
        return true;

      case CharInput():
        // Mnemonic jump: if char matches a menu item's first letter, jump to it.
        if (_open) {
          final lower = event.text.toLowerCase();
          final menu = _menus[_selectedMenu];
          for (var i = 0; i < menu.items.length; i++) {
            final item = menu.items[i];
            if (item is MenuEntry &&
                item.enabled &&
                item.label.toLowerCase().startsWith(lower)) {
              _selectedItem = i;
              _renderDropdown();
              _activateSelectedItem();
              return true;
            }
          }
        }
        // No dropdown: let text fall through to the editor. Modal otherwise.
        return _open;

      case EditingKey(:final action)
          when _open &&
              (action == EditingAction.home || action == EditingAction.end):
        final length = _menus[_selectedMenu].items.length;
        _jump(action == EditingAction.home ? -length : length);
        return true;
      case EditingKey():
      case UnknownEscape():
      case PasteInput():
        // Fall through when not modal; eat everything while a dropdown is open.
        return _open;
    }
  }

  /// Activate the bar (focus first menu) without opening a dropdown.
  void activate() {
    if (_menus.isEmpty) return;
    _active = true;
    _open = false;
    _selectedMenu = 0;
    _renderBar();
  }

  /// Deactivate and close everything.
  void deactivate() {
    _active = false;
    _open = false;
    _dropdown.hide();
    _renderBar();
  }

  /// Render the bar labels on the menu bar row. Called after construction and
  /// after resize.
  void render() {
    _computeLabelStarts();
    if (!_screen.layout.hasMenuBar) {
      deactivate();
      return;
    }
    _renderBar();
    if (_open) _renderDropdown();
  }

  /// Release the overlay.
  void dispose() {
    _cursor?.release();
    _cursor = null;
    _dropdown.dispose();
  }

  // -- Rendering -----------------------------------------------------------

  void _computeLabelStarts() {
    _labelStarts = [];
    // Labels render as ' label ' starting at the box interior (col 1), so the
    // first letter sits at col 2 (col 0 = box border, col 1 = leading space).
    var col = 2;
    for (final menu in _menus) {
      _labelStarts.add(col);
      col += visibleWidth(menu.label) + 2; // label + two spaces
    }
  }

  void _renderBar() {
    if (isActive && _screen.layout.hasMenuBar) {
      _cursor ??= _screen.claimCursor();
    } else {
      _cursor?.release();
      _cursor = null;
    }
    if (!_screen.layout.hasMenuBar) return;
    final row = _screen.layout.menuBarRow;
    if (row < 0) return;
    final w = _screen.layout.width;
    final useColor = _screen.ansi.useColor;

    // Build the full bar line.
    final parts = <String>[];
    for (var i = 0; i < _menus.length; i++) {
      final menu = _menus[i];
      final highlighted = _active && i == _selectedMenu;
      var label = ' ${menu.label} ';
      if (highlighted) {
        // Include the padding spaces inside the highlighting so text
        // doesn't shift columns.
        label = useColor
            ? _screen.colorize(
                _screen.theme.menu.barHighlight, ' ${menu.label} ')
            : '[${menu.label}]';
      } else if (_active) {
        // Dim unselected menus when bar is active.
        label = useColor
            ? _screen.colorize(_screen.theme.menu.barDim, ' ${menu.label} ')
            : ' ${menu.label} ';
      }
      parts.add(label);
    }
    final room = (w - 2).clamp(0, w);
    var content = parts.join();
    if (_active && visibleWidth(content) > room) {
      content = parts[_selectedMenu];
      _labelStarts[_selectedMenu] = 2;
    }
    final remaining = room - visibleWidth(content);
    final hint = _active
        ? navigationHints(remaining - 1,
            action: _open ? 'Enter select' : 'Enter open',
            back: _open ? 'back' : 'close',
            extra: ['←→ menu'])
        : remaining >= 11
            ? 'F10 menu'
            : '';
    final space = (remaining - visibleWidth(hint)).clamp(0, room);
    final line = content + ' ' * space + hint;

    _screen.putAtAbsolute(
      row: row,
      col: 1,
      text: line,
      maxCols: w - 2,
      moveCursor: false,
    );
  }

  void _renderDropdown() {
    if (!_open) return;
    final items = _menus[_selectedMenu].items;
    final layout = _screen.layout;
    final dropRow = layout.menuBottomBorderRow + 1;
    final room = layout.height - dropRow;
    if (items.isEmpty || room < 3 || layout.width < 4) {
      _dropdown.hide();
      return;
    }
    var width = 23;
    for (final entry in items.whereType<MenuEntry>()) {
      final needed = visibleWidth(entry.label) +
          visibleWidth(entry.shortcutHint ?? '') +
          5;
      if (needed > width) width = needed;
    }
    width = width.clamp(4, layout.width);
    final col =
        (_labelStarts[_selectedMenu] - 1).clamp(0, layout.width - width);
    final inner = width - 2;
    final showKeys = room >= 4;
    _page = (room - (showKeys ? 3 : 2)).clamp(1, items.length);
    final start = (_selectedItem - _page ~/ 2).clamp(0, items.length - _page);
    String pad(String text) => text + ' ' * (inner - visibleWidth(text));
    final lines = <String>['┌${'─' * inner}┐'];
    for (var i = start; i < start + _page; i++) {
      final item = items[i];
      if (item is! MenuEntry) {
        lines.add('├${'─' * inner}┤');
        continue;
      }
      final selected = i == _selectedItem;
      final hint = item.shortcutHint ?? '';
      final mark = selected && !_screen.ansi.useColor ? '›' : '';
      final label = mark + clipDialogText(item.label, inner - mark.length);
      final space = inner - visibleWidth(label) - visibleWidth(hint);
      var text = space > 0 ? label + ' ' * space + hint : pad(label);
      if (!item.enabled || selected) {
        final colors = _screen.theme.menu;
        text = _screen.colorize(
            !item.enabled ? colors.dropdownDisabled : colors.dropdownSelected,
            text);
      }
      lines.add('│$text│');
    }
    if (showKeys) {
      final action = items.length > _page
          ? '${_selectedItem + 1}/${items.length}'
          : '↑↓ move';
      lines.add('│${pad(navigationHints(inner, action: action))}│');
    }
    lines.add('└${'─' * inner}┘');
    _dropdown.update(
        bounds:
            Rect(row: dropRow, col: col, width: width, height: lines.length),
        lines: lines);
  }

  void _jump(int delta) {
    final items = _menus[_selectedMenu].items;
    if (items.isEmpty) return;
    final step = delta < 0 ? -1 : 1;
    final target = (_selectedItem + delta).clamp(0, items.length - 1);
    for (var i = target; i != _selectedItem; i -= step) {
      final item = items[i];
      if (item is MenuEntry && item.enabled) {
        _selectedItem = i;
        _renderDropdown();
        return;
      }
    }
  }

  // -- Navigation helpers --------------------------------------------------

  void _moveMenu(int delta) {
    _selectedMenu = (_selectedMenu + delta) % _menus.length;
    if (_selectedMenu < 0) _selectedMenu += _menus.length;
    if (_open) {
      _selectedItem = _firstSelectableItem(_selectedMenu);
      _renderBar();
      _renderDropdown();
    } else {
      _renderBar();
    }
  }

  void _moveItem(int delta) {
    final menu = _menus[_selectedMenu];
    final items = menu.items;
    var idx = _selectedItem;
    for (var attempt = 0; attempt < items.length; attempt++) {
      idx = (idx + delta) % items.length;
      if (idx < 0) idx += items.length;
      final item = items[idx];
      if (item is MenuEntry && item.enabled) {
        _selectedItem = idx;
        _renderDropdown();
        return;
      }
    }
    // No selectable item found — don't move.
  }

  void _activateSelectedItem() {
    if (!_open) return;
    final menu = _menus[_selectedMenu];
    final items = menu.items;
    if (_selectedItem < 0 || _selectedItem >= items.length) return;
    final item = items[_selectedItem];
    if (item is MenuEntry && item.enabled) {
      deactivate();
      item.onActivate();
    }
  }

  int _firstSelectableItem(int menuIdx) {
    final items = _menus[menuIdx].items;
    for (var i = 0; i < items.length; i++) {
      if (items[i] is MenuEntry && (items[i] as MenuEntry).enabled) return i;
    }
    return 0;
  }
}
