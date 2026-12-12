import 'package:tina_console/tina_console.dart';

/// Presentation values supplied by the workspace, without session/engine APIs.
final class PanelChoice {
  const PanelChoice(this.label, this.state, {required this.hidden});
  final String label, state;
  final bool hidden;
}

/// Focusable status-bar entry and its panel controls. Conversation execution
/// continues while this view owns selection keys; dialogs retain precedence.
final class PanelsStatus implements PanelInputTarget {
  PanelsStatus({
    required this.context,
    required this.choices,
    required this.restore,
    required this.minimize,
    required this.maximize,
    required this.onDismiss,
  });
  final ConsoleContext context;
  final List<PanelChoice> Function() choices;
  final void Function(int) restore, minimize, maximize;
  final void Function() onDismiss;
  OverlayRegion? _overlay;
  ScreenCursor? _cursor;
  bool _focused = false, _highlighted = false, _open = false;
  int _selected = 0;
  final _list = DialogList();
  void Function()? _releasePointer;

  void open(int index) {
    if (!_focused) return;
    _selected = index;
    _open = true;
    // Claim clicks before the underlying chat can start a text selection.
    _releasePointer ??= context.bindShortcut((event) =>
        event is MouseEvent && !context.isReadingKey && handleEvent(event));
    _render();
  }

  Screen get screen => context.screen;

  List<RenderLine> status() {
    final panels = choices();
    final hidden = panels.where((p) => p.hidden).length;
    // A single visible conversation needs no inventory label. Keep controls
    // discoverable while cycling/focused, and report even one hidden panel.
    // This leaves room for update and token indicators on narrow terminals.
    if (panels.length <= 1 && hidden == 0 && !_focused && !_highlighted) {
      return const [];
    }
    final count = '${panels.length} ${panels.length == 1 ? 'panel' : 'panels'}';
    return [
      RenderLine(runs: [
        RenderRun(
            '$count${hidden == 0 ? '' : ' ($hidden hidden)'}${_focused ? ' · Enter panels' : ''}',
            _highlighted
                ? screen.theme.border.selection
                : _focused
                    ? screen.theme.border.focus
                    : null)
      ])
    ];
  }

  @override
  Rect get bounds => Rect(
      row: screen.layout.stripRow,
      col: 0,
      width: screen.layout.width,
      height: 1);
  @override
  bool get hasFocus => _focused;
  @override
  bool get canFocus => choices().isNotEmpty;
  @override
  PanelInputMode get inputMode => PanelInputMode.commands;

  @override
  void focus() {
    _focused = true;
    _highlighted = false;
    _cursor ??= screen.claimCursor();
    context.refreshStatus();
  }

  @override
  void blur() {
    _focused = false;
    _highlighted = false;
    _open = false;
    _releasePointer?.call();
    _releasePointer = null;
    _overlay?.hide();
    onDismiss();
    _cursor?.release();
    _cursor = null;
    context.refreshStatus();
  }

  @override
  void highlight() {
    _highlighted = true;
    context.refreshStatus();
  }

  @override
  void unhighlight() {
    _highlighted = false;
    context.refreshStatus();
  }

  @override
  bool handleEvent(InputEvent event) {
    if (!_focused) return false;
    final panels = choices();
    if (panels.isEmpty) return true;
    _selected = _selected.clamp(0, panels.length - 1);
    if (event is ControlKey && event.code == ControlCode.enter) {
      if (_open) {
        restore(_selected);
      } else {
        open(_selected);
      }
      return true;
    }
    if (_open && event is MouseEvent) {
      final index = _list.hit(event);
      if (index == _selected) {
        restore(_selected);
      } else if (index != null) {
        _selected = index;
        _render();
      }
      return true;
    }
    if (_open && (event is ArrowKey || event is ScrollEvent)) {
      _selected = _list.move(event, _selected, panels.length) ?? _selected;
      _render();
      return true;
    }
    if (_open && event is CharInput) {
      switch (event.text.toLowerCase()) {
        case 'm':
          minimize(_selected);
        case 'x':
          maximize(_selected);
        default:
          return true;
      }
      refresh();
      return true;
    }
    // Selection keys never edit or submit the conversation draft.
    return event is CharInput ||
        event is PasteInput ||
        event is EditingKey ||
        event is ArrowKey ||
        (event is ControlKey &&
            (event.code == ControlCode.tab ||
                event.code == ControlCode.backspace));
  }

  void refresh() {
    context.refreshStatus();
    if (_open) _render();
  }

  void _render() {
    final panels = choices();
    if (panels.isEmpty) return;
    _selected = _selected.clamp(0, panels.length - 1);
    final layout = screen.layout;
    final width = (layout.width - 2).clamp(0, 76);
    final height =
        (panels.length + 5).clamp(0, layout.stripRow - layout.chat.row);
    final room = (height - 5).clamp(1, panels.length);
    final rect = Rect(
        row: layout.stripRow - height,
        col: (layout.width - width) ~/ 2,
        width: width,
        height: height);
    _list.begin(rect, room);
    final offset = _list.first(_selected, panels.length);
    for (var i = 0; i < room; i++) _list.mark(i + 1, offset + i);
    final body = [
      for (var i = offset; i < panels.length && i < offset + room; i++)
        '${i == _selected ? '❯' : ' '} ${panels[i].label} · ${panels[i].state}',
      'M minimize · X toggle maximize',
    ];
    final lines = dialogBoxLines(
        width: width,
        height: height,
        title: 'Panels · ${_list.position(_selected, panels.length)}',
        body: body,
        footer: '↑↓ select · Enter restore · Esc chat',
        paint: (s) => screen.colorize(screen.theme.border.focus, s));
    _overlay ??= OverlayRegion(screen, Rect.empty);
    _overlay!.update(bounds: rect, lines: lines);
  }

  void dispose() {
    blur();
    _overlay?.dispose();
    _overlay = null;
  }
}
