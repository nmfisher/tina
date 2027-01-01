import 'package:tina_console/tina_console.dart';

/// The outcome of a yes/no question: an explicit answer, or null when the
/// question was dismissed (Esc, Ctrl+C, a closed input) — never a yes.
typedef YesNoAnswer = bool?;

/// A one-question modal on a terminal the caller already owns: a title,
/// a sentence or two of explanation, and two choices. Enter confirms the
/// highlighted one, `y`/`n` answer directly, arrows (and Tab) move, Esc
/// and Ctrl+C cancel. Same shape as [SessionPicker] — an overlay region
/// over the caller's screen and an input session on the caller's editor
/// — so it runs on the startup terminal before a session exists, and
/// the editor's `readEvent` seam scripts it in tests.
///
/// The question is a sentence the application composes; the prompt only
/// lays it out. [defaultYes] sets the initial highlight, and that is all
/// it does: a dismissal is still null, whatever the default.
final class YesNoPrompt {
  YesNoPrompt(
    this.screen,
    this.editor, {
    required this.title,
    required this.message,
    this.yesLabel = 'Yes',
    this.noLabel = 'No',
    this.defaultYes = true,
    this.readEvent,
  });

  final Screen screen;
  final LineEditor editor;
  final String title;

  /// The question, as prose. Wrapped at word boundaries to the dialog.
  final String message;
  final String yesLabel;
  final String noLabel;
  final bool defaultYes;
  final Future<InputEvent> Function()? readEvent;

  OverlayRegion? _overlay;
  late bool _onYes = defaultYes;

  /// Ask and wait. Null when dismissed.
  Future<YesNoAnswer> run() async {
    _overlay = OverlayRegion(screen, Rect.empty);
    final cursor = screen.claimCursor();
    final input =
        readEvent == null ? editor.openInputSession(mouse: true) : null;
    final next = readEvent ?? input!.read;
    try {
      repaint();
      while (true) {
        final event = await next();
        if (event is ControlKey) {
          switch (event.code) {
            case ControlCode.enter:
              return _onYes;
            case ControlCode.ctrlC:
            case ControlCode.ctrlD:
              return null;
            case ControlCode.tab:
            case ControlCode.backtab:
              _onYes = !_onYes;
            default:
              break;
          }
        } else if (event is EscapeKey) {
          return null;
        } else if (event is ArrowKey) {
          if (event.direction == ArrowDirection.left ||
              event.direction == ArrowDirection.right ||
              event.direction == ArrowDirection.up ||
              event.direction == ArrowDirection.down) {
            _onYes = !_onYes;
          }
        } else if (event is CharInput) {
          final key = event.text.toLowerCase();
          if (key == 'y') return true;
          if (key == 'n') return false;
        }
        repaint();
      }
    } finally {
      input?.dispose();
      _overlay!.hide();
      _overlay!.dispose();
      _overlay = null;
      cursor.release();
    }
  }

  /// Paint the dialog at the current size. Public for a host routing
  /// resize notifications; a no-op before [run] has claimed the overlay.
  void repaint() {
    final overlay = _overlay;
    if (overlay == null) return;
    final area = dialogArea(screen.layout);
    final width = area.width.clamp(0, 72);
    final inner = width - 4;
    final body = <String>[
      ...wrapDialogWords(message, inner).map((line) =>
          screen.colorize(screen.theme.chat.dim, line)),
    ];
    final footer = _footer();
    // Title + blank + prose + blank + footer + two borders.
    final height = (body.length + 6).clamp(4, area.height);
    final bounds = Rect(
        row: area.row + (area.height - height) ~/ 2,
        col: area.col + (area.width - width) ~/ 2,
        width: width,
        height: height);
    final lines = dialogBoxLines(
      width: width,
      height: height,
      title: title,
      body: ['', ...body, ''],
      footer: footer,
      paint: (text) => screen.colorize(screen.theme.border.focus, text),
    );
    overlay.update(bounds: bounds, lines: lines);
  }

  String _footer() {
    final theme = screen.theme;
    final yes = _onYes ? theme.border.selection : theme.chat.dim;
    final no = _onYes ? theme.chat.dim : theme.border.selection;
    return '${screen.colorize(yes, '❯ $yesLabel')}   '
        '${screen.colorize(no, '$noLabel')}   '
        '${screen.colorize(theme.chat.dim, 'y/n · Enter · Esc')}';
  }
}

/// The line-mode question for a terminal without a full-screen session —
/// the `pickSession` to `YesNoPrompt`'s `SessionPicker`: one prompt line,
/// `y`/`n` (or Enter for the default), anything else asks again, EOF or
/// `q` dismisses.
YesNoAnswer askYesNo(
  String message, {
  required String? Function() readLine,
  required void Function(String) writeLine,
  bool defaultYes = true,
}) {
  final hint = defaultYes ? '[Y/n]' : '[y/N]';
  while (true) {
    writeLine('$message $hint');
    final answer = readLine()?.trim().toLowerCase();
    if (answer == null || answer == 'q' || answer == 'esc') return null;
    if (answer.isEmpty) return defaultYes;
    if (answer == 'y' || answer == 'yes') return true;
    if (answer == 'n' || answer == 'no') return false;
    writeLine("Answer 'y' or 'n'.");
  }
}
