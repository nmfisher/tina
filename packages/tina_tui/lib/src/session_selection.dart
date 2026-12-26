import 'package:tina_console/tina_console.dart';

/// A saved-session row supplied by the application. The picker never opens a
/// store or constructs a session.
final class SessionChoice {
  const SessionChoice(
      {required this.id,
      required this.entries,
      this.title,
      this.summary,
      this.model,
      this.lastSavedAt});
  final String id;
  final int entries;
  final String? title, summary, model;
  final DateTime? lastSavedAt;
}

/// A line-based picker before the full-screen terminal starts. Blank input,
/// q and EOF cancel without starting an agent or contacting a provider.
String? pickSession(
  List<SessionChoice> sessions, {
  required String? Function() readLine,
  required void Function(String) writeLine,
}) {
  for (var i = 0; i < sessions.length; i++) {
    final s = sessions[i];
    // Persisted titles must not inject terminal control sequences.
    final id = s.id.replaceAll(RegExp(r'[\x00-\x1f\x7f-\x9f]'), ' ');
    final summary = _preview(s);
    writeLine(
        '${i + 1}. ${sessionSavedTime(s)}  $summary  ($id, ${s.entries} entries)');
  }
  while (sessions.isNotEmpty) {
    writeLine('Select session [1-${sessions.length}], or Enter/q to cancel:');
    final answer = readLine()?.trim();
    if (answer == null || answer.isEmpty || answer.toLowerCase() == 'q') {
      return null;
    }
    final number = int.tryParse(answer);
    if (number != null && number >= 1 && number <= sessions.length) {
      return sessions[number - 1].id;
    }
    writeLine('Enter a number from 1 to ${sessions.length}.');
  }
  return null;
}

String _preview(SessionChoice session) {
  final title = session.title?.trim();
  final text = title != null && title.isNotEmpty
      ? title
      : session.summary ?? 'Untitled session';
  return clipDialogText(text, 160);
}

String sessionSavedTime(SessionChoice session) {
  final at = session.lastSavedAt?.toLocal();
  if (at == null) return 'Unknown save time';
  String two(int n) => n.toString().padLeft(2, '0');
  return '${at.year}-${two(at.month)}-${two(at.day)} ${two(at.hour)}:${two(at.minute)}';
}

/// Startup UI only: selecting a session neither assembles plugins nor calls a
/// model. The caller owns terminal setup/cleanup and resize notifications.
class SessionPicker {
  SessionPicker(this.screen, this.editor, this.sessions, {this.readEvent});
  final Screen screen;
  final LineEditor editor;
  final List<SessionChoice> sessions;
  final Future<InputEvent> Function()? readEvent;
  OverlayRegion? _overlay;
  final _list = DialogList();
  String _query = '';
  int _selected = 0;
  int _beforeSearch = 0;
  late List<SessionChoice> _matches = sessions;

  void _filter(String query) {
    if (_query.isEmpty) _beforeSearch = _selected;
    _query = query;
    final words = query.toLowerCase().trim().split(RegExp(r'\s+'));
    _matches = sessions.where((s) {
      final text = [s.title, s.summary, s.model, s.id, sessionSavedTime(s)]
          .whereType<String>()
          .join(' ')
          .toLowerCase();
      return words.every(text.contains);
    }).toList();
    _selected = query.isEmpty ? _beforeSearch : 0;
    _list.reset();
  }

  void repaint() {
    final overlay = _overlay;
    if (overlay == null) return;
    final area = dialogArea(screen.layout);
    final width = area.width.clamp(0, 110);
    final height = area.height;
    final bounds = Rect(
        row: area.row,
        col: area.col + (area.width - width) ~/ 2,
        width: width,
        height: height);
    final twoRows = height >= 8;
    final rowsPerSession = twoRows ? 2 : 1;
    final showSearch = height >= 6;
    final page = ((height - (showSearch ? 5 : 4)) ~/ rowsPerSession)
        .clamp(1, sessions.length);
    _list.begin(bounds, page);
    final top = _list.first(_selected, _matches.length);
    final body = <String>[
      if (showSearch)
        _query.isEmpty ? 'Type to search sessions' : 'Find: $_query',
      if (_matches.isEmpty) 'No matches · Esc clears search'
    ];
    for (var i = top; i < _matches.length && i < top + page; i++) {
      final session = _matches[i];
      _list.mark(body.length + 1, i);
      if (twoRows) _list.mark(body.length + 2, i);
      final marker = i == _selected ? '❯' : ' ';
      final text = '$marker ${sessionSavedTime(session)}  ${_preview(session)}';
      body.add(i == _selected
          ? screen.colorize(screen.theme.border.selection, text)
          : text);
      if (twoRows) {
        body.add(screen.colorize(screen.theme.chat.dim,
            '  ${clipDialogText(session.model ?? '', width)}  ${clipDialogText(session.id, width)}'));
      }
    }
    final footer = navigationHints(width - 4,
        action: _matches.isEmpty ? '' : 'Enter resume',
        back: _query.isEmpty ? 'cancel' : 'clear',
        extra: ['↑↓ move', if (_matches.length > page) 'PgUp/PgDn']);
    final lines = height < 4
        ? [body.first, footer].take(height).toList()
        : dialogBoxLines(
            width: width,
            height: height,
            title:
                'Resume session · ${_list.position(_selected, _matches.length)} · last saved (local)',
            body: body,
            footer: footer,
            paint: (text) => screen.colorize(screen.theme.border.focus, text));
    overlay.update(bounds: bounds, lines: lines);
  }

  Future<String?> run() async {
    if (sessions.isEmpty) return null;
    _overlay = OverlayRegion(screen, Rect.empty);
    final cursor = screen.claimCursor();
    final input =
        readEvent == null ? editor.openInputSession(mouse: true) : null;
    final next = readEvent ?? input!.read;
    try {
      repaint();
      while (true) {
        final event = await next();
        if (event is EscapeKey && _query.isNotEmpty) {
          _filter('');
        } else if (event is EscapeKey ||
            event is ControlKey &&
                (event.code == ControlCode.ctrlC ||
                    event.code == ControlCode.ctrlD)) {
          return null;
        } else if (event is ControlKey && event.code == ControlCode.enter) {
          if (_matches.isNotEmpty) return _matches[_selected].id;
        } else if (event is MouseEvent) {
          final hit = _list.hit(event);
          if (hit == _selected) return _matches[_selected].id;
          if (hit != null) _selected = hit;
        } else if (DialogList.filter(event, _query) case final text?) {
          _filter(text);
        } else {
          _selected =
              _list.move(event, _selected, _matches.length) ?? _selected;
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
}
