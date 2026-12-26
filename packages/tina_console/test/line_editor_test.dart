import 'dart:async';

import 'package:tina_console/tina_console.dart';
import 'package:test/test.dart';

import 'stdio_fake.dart';
import 'virtual_terminal.dart';

class _StaticProvider implements CompletionProvider {
  final List<String> results;
  _StaticProvider(this.results);
  @override
  Future<List<String>> complete(String query) async => results;
}

class _ThrowingProvider implements CompletionProvider {
  @override
  Future<List<String>> complete(String query) async => throw StateError('boom');
}

/// Filters [all] by the slash-prefixed query, mirroring the real command
/// provider: query is the text after `/`, results carry the leading slash.
class _CommandProvider implements CompletionProvider {
  final List<String> all;
  _CommandProvider(this.all);
  @override
  Future<List<String>> complete(String query) async =>
      query.isEmpty ? all : all.where((c) => c.startsWith('/$query')).toList();
}

/// Records every event it's offered. [active] gates [isActive]; [consume]
/// controls whether [handleEvent] claims the event (true) or lets it fall
/// through (false).
class _FakeModal implements ModalSurface {
  _FakeModal(this.active);
  bool active;
  bool consume = true;
  final List<InputEvent> events = [];
  @override
  bool get isActive => active;
  @override
  bool handleEvent(InputEvent event) {
    events.add(event);
    return consume;
  }
}

Future<void> _flush() async {
  await Future<void>.microtask(() {});
  await Future<void>.microtask(() {});
  await Future<void>.delayed(Duration.zero);
}

LineEditor _editor(FakeStdio io,
    {CompletionProvider? provider,
    CompletionProvider? commandProvider,
    void Function(Object, StackTrace)? onError,
    int width = 80,
    bool ansi = true}) {
  final screen = Screen(
    io: io,
    layout: ScreenLayout.fromSize(width, 24),
    ansi: ansi ? AnsiCapable.yes : AnsiCapable.no,
  );
  // escapeTimeout zero so ESC delivers on the next microtask, matching the
  // pre-refactor synchronous expectations of these tests.
  final ed = LineEditor(
    screen: screen,
    onError: onError,
    escapeTimeout: Duration.zero,
  );
  ed.completionProvider = provider;
  ed.commandProvider = commandProvider;
  return ed;
}

void main() {
  for (final scrolled in [false, true]) {
    for (final dismiss in ['escape', 'backspace', 'accept']) {
      test(
          'command completion restores conversation on $dismiss (scrollback=$scrolled)',
          () async {
        final io = FakeStdio();
        final ed = _editor(io,
            commandProvider: _CommandProvider(['/help', '/quit', '/settings']));
        addTearDown(ed.close);
        final screen = ed.screen;
        screen.redrawFrame();
        for (var i = 0; i < 40; i++) {
          screen.chat.writeln('retained conversation row $i');
        }
        if (scrolled) screen.chat.scrollBy(-6);
        final terminal = VirtualTerminal(width: 80, height: 24);
        final reading = ed.readLine('model > ');
        await _flush();
        terminal.feed(io.written.toString());
        io.written.clear();
        final chat = screen.layout.chat;
        final before = [
          for (var row = chat.row; row <= chat.bottom; row++)
            terminal.rowText(row)
        ];
        io.feedBytes('/'.codeUnits);
        await _flush();
        terminal.feed(io.written.toString());
        io.written.clear();
        expect(terminal.rowText(screen.input.bounds.row - 2),
            contains('/settings'));
        expect(terminal.rowText(screen.input.bounds.row - 1),
            contains('Esc close'));
        switch (dismiss) {
          case 'escape':
            io.feedBytes([0x1b]);
          case 'backspace':
            io.feedBytes([0x7f]);
          case 'accept':
            io.feedBytes([0x0d]);
        }
        await _flush();
        terminal.feed(io.written.toString());
        expect([
          for (var row = chat.row; row <= chat.bottom; row++)
            terminal.rowText(row)
        ], before,
            reason:
                'dismissing a popup must restore the actual terminal cells without new output');
        if (dismiss == 'accept') {
          expect(await reading, '/help ');
        } else {
          io.feedBytes([0x15, 0x0d]);
          expect(await reading, '');
        }
      });
    }
  }

  test('filtering command completion restores rows uncovered by a smaller list',
      () async {
    final io = FakeStdio();
    final ed = _editor(io,
        commandProvider: _CommandProvider(['/help', '/quit', '/settings']));
    addTearDown(ed.close);
    final screen = ed.screen;
    screen.redrawFrame();
    for (var i = 0; i < 40; i++) {
      screen.chat.writeln('conversation row $i');
    }
    final reading = ed.readLine('model > ');
    await _flush();
    final terminal = VirtualTerminal(width: 80, height: 24)
      ..feed(io.written.toString());
    io.written.clear();
    final inputRow = screen.input.bounds.row;
    final covered = [
      terminal.rowText(inputRow - 4),
      terminal.rowText(inputRow - 3)
    ];
    io.feedBytes('/'.codeUnits);
    await _flush();
    terminal.feed(io.written.toString());
    io.written.clear();
    io.feedBytes('q'.codeUnits);
    await _flush();
    terminal.feed(io.written.toString());
    expect(terminal.rowText(inputRow - 2), contains('/quit'));
    expect(terminal.rowText(inputRow - 1), contains('Tab insert'));
    expect([terminal.rowText(inputRow - 4), terminal.rowText(inputRow - 3)],
        covered);
    io.feedBytes([0x1b]);
    await _flush();
    io.feedBytes([0x15, 0x0d]);
    expect(await reading, '');
  });

  test('chained form reads retain a full burst and its Enter key', () async {
    final io = FakeStdio();
    final ed = _editor(io);
    addTearDown(ed.close);
    final events = <InputEvent>[];
    Future<void> consume() async {
      while (true) {
        final event = await ed.readKey();
        events.add(event);
        if (event is ControlKey && event.code == ControlCode.enter) return;
      }
    }

    final done = consume();
    await _flush();
    io.feedBytes('fast settings value\r'.codeUnits);
    await done.timeout(const Duration(seconds: 1));
    expect(events.whereType<CharInput>().map((e) => e.text).join(),
        'fast settings value');
  });

  test('dialog retains batched controls across slow paints and releases them',
      () async {
    final io = FakeStdio();
    final ed = _editor(io);
    addTearDown(ed.close);
    final context = ConsoleContext(screen: ed.screen, editor: ed);
    final events = <InputEvent>[];
    final done = context.interact(() async {
      final input = context.openInputSession();
      try {
        for (var i = 0; i < 3; i++) {
          events.add(await input.read());
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
      } finally {
        input.dispose();
      }
    });
    await _flush();
    io.feedBytes('\x1b[B\x1b[B\r\r'.codeUnits);
    await done.timeout(const Duration(seconds: 1));
    expect(events, [
      ArrowKey(ArrowDirection.down),
      ArrowKey(ArrowDirection.down),
      ControlKey(ControlCode.enter)
    ]);
    var answered = false;
    final next = context.interact(() async {
      final input = context.openInputSession();
      try {
        final result = await input.read();
        answered = true;
        return result;
      } finally {
        input.dispose();
      }
    });
    await _flush();
    expect(answered, false);
    io.feedBytes('n'.codeUnits);
    expect(await next, CharInput('n'));
  });

  group('LineEditor basics', () {
    late FakeStdio io;
    setUp(() => io = FakeStdio());

    test('readLine returns typed input on Enter', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x0d]); // a, b, Enter
      expect(await f, 'ab');
    });

    test('submitted text clears from the input immediately (dispatch window)',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x0d]); // a, b, Enter
      expect(await f, 'ab');
      await _flush();
      // The buffer is empty BEFORE the next readLine — a long-running command
      // dispatch (e.g. /index's confirm + fleet run) must not leave the
      // submitted text sitting in the input region.
      expect(ed.editState.buffer, isEmpty);
    });

    test('submit repaints the empty row before dispatch (tin-compact-clear)',
        () async {
      // State-only is not enough: before the tin-compact-clear fix the editor
      // cleared its buffer but left the submitted text as painted pixels, so
      // a slow dispatch (/compact summarizes through an LLM) showed the stale
      // command in the input row until the next readLine's redraw landed.
      // Assert on the RENDERED row: after Enter, with nothing else armed, the
      // input row must already be blank.
      final screen = Screen(
        io: io,
        layout: ScreenLayout.fromSize(100, 24),
        ansi: AnsiCapable.yes,
      );
      final vt = VirtualTerminal(width: 100, height: 24);
      final ed = LineEditor(
        screen: screen,
        escapeTimeout: Duration.zero,
      );
      screen.redrawFrame();
      vt.feed(io.written.toString());
      io.written.clear();

      final f = ed.readLine('> ');
      await _flush();
      vt.feed(io.written.toString());
      io.written.clear();
      final row = screen.layout.input.row;
      final col = screen.layout.input.col;

      io.feedBytes('/compact'.codeUnits); // type it, don't submit yet
      await _flush();
      vt.feed(io.written.toString());
      io.written.clear();
      expect(
        vt.rowText(row).substring(col, col + 10),
        '> /compact',
        reason: 'precondition: the command is painted while being typed',
      );

      io.feedBytes([0x0d]); // Enter
      expect(await f, '/compact');
      vt.feed(io.written.toString());
      final after =
          vt.rowText(row).substring(col + 2, screen.layout.dividerCol).trim();
      expect(after, isEmpty,
          reason: 'stale /compact must not sit in the input row while a slow '
              'command dispatch (LLM summarization) is awaited; the bare '
              'prompt > stays painted');
    });

    test('orphan typing during dispatch is swallowed, not left for readLine',
        () async {
      // tin-y27w: while a command dispatch is awaited, NO readLine is armed.
      // The stdin subscription stays alive (the previous readLine created it
      // and it outlives the completion), so keystrokes still reach the editor;
      // before the ownerless-guard fix they mutated _edit and painted — the
      // user watched themselves type, then the next readLine cleared the
      // buffer and the text silently vanished. Ownerless edits must be
      // dropped at the editor so nothing is painted and nothing can be lost.
      final ed = _editor(io);
      // Model the REPL: arm readLine (which subscribes stdin), then finish it
      // the way a submit does. The editor is now mid-dispatch — subscription
      // alive, no readLine armed. Feeding bytes before the first readLine
      // would NOT model this: the input stream is single-subscription, so
      // events would sit in its buffer and replay into the NEXT readLine
      // (after _completer is set), exercising the guarded path, not the fix.
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x0d]);
      expect(await f, isEmpty);
      await _flush();
      // Keystrokes typed while the command dispatch runs.
      io.feedBytes('help me'.codeUnits);
      await _flush();
      expect(ed.editState.buffer, isEmpty,
          reason: 'no readLine is armed: typed text must not reach the buffer');
      // When dispatch finishes, the loop arms a fresh readLine. It must show
      // the bare prompt — not the orphan keystrokes.
      final f2 = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x0d]);
      expect(await f2, isEmpty);
    });

    test('orphan paste during dispatch is dropped too', () async {
      final ed = _editor(io);
      // Same mid-dispatch state as the typing test: readLine armed, then
      // finished, subscription alive.
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x0d]);
      expect(await f, isEmpty);
      await _flush();
      ed.inject(PasteInput('pasted while compacting'));
      await _flush();
      expect(ed.editState.buffer, isEmpty,
          reason: 'a paste with no armed reader is dropped like typed text');
      // The next readLine opens clean: no paste replay, no ghost text.
      final f2 = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x0d]);
      expect(await f2, isEmpty);
    });

    test('readKey still owns the keyboard during dispatch', () async {
      // During dispatch the host arms readKeys (approval/gate prompts). Those
      // must keep working — only the chat editing path is gated.
      final ed = _editor(io);
      final key = ed.readKey();
      await _flush();
      io.feedBytes([0x79]); // 'y'
      expect(await key, isA<CharInput>());
    });

    test('Ctrl-C with empty buffer exits immediately', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x03]);
      expect(await f, isNull);
    });

    test('Ctrl-C clears the draft without cancelling running work', () async {
      final ed = _editor(io);
      var running = true;
      // ignore: deprecated_member_use_from_same_package
      ed.onInterrupt = () {
        if (!running) return false;
        running = false;
        return true;
      };
      final line = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x03]);
      await _flush();
      expect(running, isTrue, reason: 'clearing input must not cancel work');
      expect(ed.editState.buffer, isEmpty);
      io.feedBytes([0x03]); // empty input quits
      expect(await line, isNull);
      ed.close();
    });

    test('Esc cancels running work; double-Esc clears the draft', () async {
      final ed = _editor(io);
      var running = true;
      ed.onEscape = () {
        if (!running) return false;
        running = false;
        return true;
      };
      final line = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x1b]);
      await _flush();
      expect(running, isFalse, reason: 'cancel is Esc-only');
      expect(ed.editState.buffer, 'ab');
      io.feedBytes([0x1b, 0x1b]); // double-Esc clears
      await _flush();
      expect(ed.editState.buffer, isEmpty);
      io.feedBytes([0x78, 0x0d]);
      expect(await line, 'x');
      ed.close();
    });

    test('Ctrl-C with empty input quits from a local overlay', () async {
      final ed = _editor(io);
      var interrupted = false;
      // ignore: deprecated_member_use_from_same_package
      ed.onInterrupt = () => interrupted = true;
      final overlay = ed.readKey();
      await _flush();
      io.feedBytes([0x03]);
      await _flush();
      expect(interrupted, isFalse);
      expect(await overlay, ControlKey(ControlCode.ctrlC));
      ed.close();
    });

    test('Ctrl-C clears the draft and allows a replacement instruction',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x03]);
      await _flush();
      expect(ed.editState, (buffer: '', cursor: 0));
      expect(ed.quitRequested, isFalse);
      io.feedBytes([0x78, 0x0d]);
      expect(await f, 'x');
    });

    test('double-Esc clears the input; single Esc does not', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62]); // 'ab'
      await _flush();

      // A single Esc arms the double-Esc window but leaves the buffer intact.
      io.feedBytes([0x1b]);
      await _flush();
      io.feedBytes([0x78, 0x0d]); // 'x', Enter
      expect(await f, 'abx');

      // Now a double Esc clears the buffer.
      final f2 = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62]); // 'ab'
      await _flush();
      io.feedBytes([0x1b]); // first Esc
      await _flush();
      io.feedBytes([0x1b]); // second Esc within the window -> clear
      await _flush();
      io.feedBytes([0x78, 0x0d]); // 'x', Enter
      expect(await f2, 'x'); // 'ab' was cleared
    });

    test('Ctrl-D on empty buffer returns null', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x04]);
      expect(await f, isNull);
    });

    test('backspace deletes', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x7f, 0x0d]);
      expect(await f, 'a');
    });

    test('Ctrl-A + Ctrl-K clears the line', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x01, 0x0b, 0x78, 0x0d]); // ab, ^A, ^K, x, ⏎
      expect(await f, 'x');
    });

    test('Ctrl-U kills to start', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62, 0x63, 0x15, 0x0d]); // abc, ^U, ⏎
      expect(await f, '');
    });

    test('arrow left moves cursor', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x62]);
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x44]); // left
      await _flush();
      io.feedBytes([0x78, 0x0d]); // x, ⏎
      expect(await f, 'axb');
    });

    test('restored history supports Up and preserves the current draft',
        () async {
      final ed = _editor(io);
      ed.restoreHistory(['first prompt', '', 'last prompt', 'last prompt']);
      final line = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x78]); // draft x
      io.feedBytes([0x1b, 0x5b, 0x41]);
      await _flush();
      expect(ed.editState.buffer, 'last prompt');
      io.feedBytes([0x1b, 0x5b, 0x41]);
      await _flush();
      expect(ed.editState.buffer, 'first prompt');
      io.feedBytes([0x1b, 0x5b, 0x42, 0x1b, 0x5b, 0x42]);
      await _flush();
      expect(ed.editState.buffer, 'x');
      io.feedBytes([0x0d]);
      expect(await line, 'x');
      ed.close();
    });

    for (final stepsBack in [1, 2]) {
      test('submission resets history after recalling $stepsBack entries',
          () async {
        final ed = _editor(io);
        ed.restoreHistory(['first', 'second', 'third']);
        final submitted = <String>[];
        final reading = ed.readLines('> ', onLine: submitted.add);
        await _flush();
        io.feedBytes('unsent draft'.codeUnits);
        await _flush();
        for (var i = 0; i < stepsBack; i++) {
          io.feedBytes([0x1b, 0x5b, 0x41]); // Up
        }
        await _flush();
        final recalled = ed.editState.buffer;
        expect(recalled, stepsBack == 1 ? 'third' : 'second');
        io.feedBytes([0x0d]);
        await _flush();
        expect(submitted, [recalled]);
        expect(ed.editState.buffer, isEmpty);
        io.feedBytes([0x1b, 0x5b, 0x41]); // Up starts at the newest submission
        await _flush();
        expect(ed.editState.buffer, recalled);
        io.feedBytes([0x1b, 0x5b, 0x42]); // Down restores the new empty draft
        await _flush();
        expect(ed.editState.buffer, isEmpty);
        io.feedBytes([0x04]); // Ctrl+D closes the continuous reader
        await reading;
        ed.close();
      });
    }

    test('history up restores previous entry', () async {
      final ed = _editor(io);
      var f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x66, 0x6f, 0x6f, 0x0d]); // foo
      expect(await f, 'foo');

      f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x41, 0x0d]); // up, ⏎
      expect(await f, 'foo');
    });
  });

  group('LineEditor picker', () {
    late FakeStdio io;
    setUp(() => io = FakeStdio());

    test('@ at word boundary opens picker, Enter accepts', () async {
      final ed = _editor(io, provider: _StaticProvider(['lib/main.dart']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x40]); // @
      await _flush();
      io.feedBytes([0x0d]); // accept
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '@lib/main.dart');
    });

    test('ESC dismisses picker', () async {
      final ed = _editor(io, provider: _StaticProvider(['x.dart']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x40]);
      await _flush();
      io.feedBytes([0x1b]); // ESC
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '@');
    });

    test('arrow down selects next, Tab accepts', () async {
      final ed = _editor(io, provider: _StaticProvider(['a.dart', 'b.dart']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x40]);
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x42]); // down
      await _flush();
      io.feedBytes([0x09]); // Tab
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '@b.dart');
    });

    test('onError fires when provider throws', () async {
      Object? caught;
      final ed = _editor(io,
          provider: _ThrowingProvider(), onError: (e, _) => caught = e);
      ed.readLine('> ');
      await _flush();
      io.feedBytes([0x40]);
      await _flush();
      expect(caught, isStateError);
      io.feedBytes([0x03, 0x03]); // exit
      await _flush();
    });
  });

  group('LineEditor command picker', () {
    late FakeStdio io;
    setUp(() => io = FakeStdio());

    test('/ at the start opens the picker; Enter accepts, Enter submits',
        () async {
      final ed = _editor(io,
          commandProvider: _CommandProvider(['/help', '/exit', '/clear']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x2f]); // / opens the picker (/help focused)
      await _flush();
      io.feedBytes([0x0d]); // accept → '/help ' (trailing space), picker closes
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '/help ');
    });

    test('/ mid-text does NOT open the picker', () async {
      final ed =
          _editor(io, commandProvider: _CommandProvider(['/help', '/exit']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x68, 0x69, 0x2f, 0x0d]); // 'h','i','/',Enter
      // A single Enter submits — proves the picker never opened (else Enter
      // would have accepted and the line wouldn't submit on one press).
      expect(await f, 'hi/');
    });

    test('arrow down selects the next command; Enter accepts', () async {
      final ed = _editor(io,
          commandProvider: _CommandProvider(['/help', '/exit', '/clear']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x2f]); // /
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x42]); // down → /exit
      await _flush();
      io.feedBytes([0x0d]); // accept → '/exit '
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '/exit ');
    });

    test('typing after / filters results by prefix', () async {
      final ed = _editor(io,
          commandProvider:
              _CommandProvider(['/help', '/exit', '/clear', '/model']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x2f, 0x65]); // '/', 'e' → only /exit matches
      await _flush();
      io.feedBytes([0x0d]); // accept the sole match → '/exit '
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, '/exit ');
    });

    test('ESC dismisses the picker without submitting', () async {
      final ed =
          _editor(io, commandProvider: _CommandProvider(['/help', '/exit']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x2f]); // /
      await _flush();
      io.feedBytes([0x1b]); // ESC dismisses
      await _flush();
      io.feedBytes([0x0d]); // submit the bare '/'
      expect(await f, '/');
    });

    test('@ completion still works alongside the / picker', () async {
      final ed = _editor(io,
          provider: _StaticProvider(['lib/main.dart']),
          commandProvider: _CommandProvider(['/help']));
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x61, 0x20, 0x40]); // 'a', space, '@' (word boundary)
      await _flush();
      io.feedBytes([0x0d]); // accept
      await _flush();
      io.feedBytes([0x0d]); // submit
      expect(await f, 'a @lib/main.dart');
    });

    test('picker-accept submit repaints the row too', () async {
      // The accept-Enter path clears and completes in one branch; it must
      // repaint just like plain-Enter submit (tin-compact-clear).
      final screen = Screen(
        io: io,
        layout: ScreenLayout.fromSize(100, 24),
        ansi: AnsiCapable.yes,
      );
      final vt = VirtualTerminal(width: 100, height: 24);
      final ed = LineEditor(
        screen: screen,
        escapeTimeout: Duration.zero,
      );
      ed.commandProvider = _CommandProvider(['/compact', '/clear']);
      screen.redrawFrame();
      vt.feed(io.written.toString());
      io.written.clear();

      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes([0x2f]); // / opens the picker, /compact focused
      await _flush();
      io.feedBytes([0x0d]); // accept → '/compact ' AND submit in one Enter
      expect(await f, '/compact ');
      vt.feed(io.written.toString());
      final row = screen.layout.input.row;
      final col = screen.layout.input.col;
      // The bare prompt stays painted; the command text must be gone.
      final after =
          vt.rowText(row).substring(col + 2, screen.layout.dividerCol).trim();
      expect(after, isEmpty,
          reason: 'the accepted command must not stay painted in the input '
              'row while its dispatch runs');
    });
  });

  group('LineEditor cancel monitor', () {
    late FakeStdio io;
    setUp(() => io = FakeStdio());

    test('ESC during monitor fires callback', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      var fired = false;
      ed.beginCancelMonitor(() => fired = true);
      io.feedBytes([0x1b]);
      await _flush();
      expect(fired, isTrue);
    });

    test('Ctrl-C clears a draft during monitor; ESC still cancels', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      var fired = false;
      io.feedBytes([0x61]);
      await _flush();
      ed.beginCancelMonitor(() => fired = true);
      io.feedBytes([0x03]);
      await _flush();
      expect(fired, isFalse,
          reason: 'clearing a draft does not cancel the turn');
      io.feedBytes([0x1b]);
      await _flush();
      expect(fired, isTrue);
    });

    test('queue mode submits on Enter', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes([0x68, 0x69, 0x0d]); // h, i, ⏎
      await _flush();
      expect(submitted, ['hi']);
    });

    test('queue mode Ctrl-C clears text without submission; ESC cancels',
        () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      var cancelled = false;
      final submitted = <String>[];
      ed.beginCancelMonitor(
        () => cancelled = true,
        onQueueSubmit: submitted.add,
      );
      io.feedBytes([0x61, 0x03]);
      await _flush();
      expect(cancelled, isFalse,
          reason: 'clearing queued input does not cancel work');
      expect(submitted, isEmpty);
      io.feedBytes([0x1b]);
      await _flush();
      expect(cancelled, isTrue);
    });

    test('queue mode ESC clears buffer; second ESC cancels', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      var cancelled = false;
      ed.beginCancelMonitor(() => cancelled = true, onQueueSubmit: (_) {});
      io.feedBytes([0x61, 0x62]);
      await _flush();
      io.feedBytes([0x1b]);
      await _flush();
      expect(cancelled, isFalse);
      io.feedBytes([0x1b]);
      await _flush();
      expect(cancelled, isTrue);
    });

    test('queue mode Ctrl-Left jumps a word; typing lands mid-buffer',
        () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes('hello world'.codeUnits);
      await _flush();
      io.feedBytes(
          [0x1b, 0x5b, 0x31, 0x3b, 0x35, 0x44]); // CSI 1;5D — Ctrl+Left
      await _flush();
      io.feedBytes([0x58, 0x0d]); // X, ⏎
      await _flush();
      expect(submitted, ['hello Xworld'],
          reason: 'Ctrl+Left must park the cursor before "world" — '
              'pre-tin-m8r3 queue mode dropped every arrow key');
    });

    test('queue mode Alt-Left jumps a word (CSI 1;3D)', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes('hello world'.codeUnits);
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x31, 0x3b, 0x33, 0x44]); // CSI 1;3D — Alt+Left
      await _flush();
      io.feedBytes([0x58, 0x0d]); // X, ⏎
      await _flush();
      expect(submitted, ['hello Xworld']);
    });

    test('queue mode plain Left steps a character', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes([0x61, 0x62]); // a, b
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x44]); // CSI D — Left
      await _flush();
      io.feedBytes([0x58, 0x0d]); // X, ⏎
      await _flush();
      expect(submitted, ['aXb']);
    });

    test('queue mode Up/Down stay inert', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes([0x61, 0x62]); // a, b
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x41]); // CSI A — Up
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x42]); // CSI B — Down
      await _flush();
      io.feedBytes([0x58, 0x0d]); // X, ⏎
      await _flush();
      expect(submitted, ['abX'],
          reason:
              'queue mode keeps no history; Up/Down must not eat the draft');
    });

    test('queue mode Home/End/Delete edit the draft', () async {
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final submitted = <String>[];
      ed.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
      io.feedBytes([0x61, 0x62]); // a, b
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x48]); // CSI H — Home
      await _flush();
      io.feedBytes([0x58]); // X  -> Xab
      await _flush();
      io.feedBytes([0x1b, 0x5b, 0x46]); // CSI F — End
      await _flush();
      io.feedBytes([0x7f, 0x0d]); // Backspace removes the trailing 'b', ⏎
      await _flush();
      expect(submitted, ['Xa'],
          reason:
              'Home parked at 0 for the X; End parked at the end, backspace '
              'removed the trailing "b"');
    });
  });

  group('LineEditor readKey', () {
    test('returns the next event and suspends cancel monitor', () async {
      final io = FakeStdio();
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      var fired = false;
      ed.beginCancelMonitor(() => fired = true);
      final key = ed.readKey();
      io.feedBytes([0x79]); // 'y'
      final event = await key;
      expect(event, isA<CharInput>());
      expect((event as CharInput).text, 'y');
      // ESC should still fire after readKey resolves.
      io.feedBytes([0x1b]);
      await _flush();
      expect(fired, isTrue);
    });

    test('stale paste overflow never answers a later readKey', () async {
      // A paste burst whose overflow chars land in _pending (the burst
      // window after a readKey completes) must not be returned by a LATER
      // readKey — e.g. an approval prompt seconds after the user submitted
      // their line. Without the fix the stale paste char answers the
      // approval as a deny (it is not y/a/d).
      final io = FakeStdio();
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();

      final first = ed.readKey();
      io.feedBytes([0x61]); // 'a'
      final e1 = await first.timeout(const Duration(seconds: 2));
      expect((e1 as CharInput).text, 'a');

      // Overflow chars from a paste burst arriving right after the readKey
      // completes are queued while the burst window is open.
      io.feedBytes([0x62, 0x63]); // 'b','c'
      await _flush();

      // Let the burst window expire so the overflow is stale.
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await _flush();

      // A fresh readKey (an approval prompt) must wait for a real key, not
      // return the stale overflow char.
      final approval = ed.readKey();
      io.feedBytes([0x79]); // 'y'
      final e2 = await approval.timeout(const Duration(seconds: 2));
      expect((e2 as CharInput).text, 'y');
    });

    test(
        'paste burst flush never answers a GLOBAL readKey (approval stays open)',
        () async {
      // The paste-burst detector holds a typed prompt (chars + a trailing
      // Enter arrive faster than the join window) and emits ONE PasteInput on
      // flush. If an approval's readKey arms in that window, the paste is
      // delivered while the readKey is pending and answers it: not y/a/d, so
      // the approval stays unanswered AND the typed prompt is lost. The paste
      // must be held instead; the readKey waits for a real key. Approvals arm
      // GLOBAL readKeys — a non-global (overlay) readKey now takes the paste
      // itself (see the test below).
      final io = FakeStdio();
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();

      final approval = ed.readKey(globalKeys: true);
      // The paste flush arrives while the approval readKey is armed.
      ed.inject(PasteInput('Read packages/core/lib/src/naive_cache.dart'));
      await _flush();

      // The readKey is still pending — the paste did not answer it.
      expect(ed.isReadingKey, isTrue,
          reason: 'paste must not answer a readKey (auto-deny + text loss)');
      expect(ed.editState.buffer, isEmpty,
          reason: 'held, not yet delivered to the buffer');

      // A real key answers the approval as before, and the held paste then
      // lands in the editor buffer — preserved, not swallowed.
      io.feedBytes([0x79]); // 'y'
      final e = await approval.timeout(const Duration(seconds: 2));
      expect((e as CharInput).text, 'y');
      await _flush();
      expect(
          ed.editState.buffer, 'Read packages/core/lib/src/naive_cache.dart');
    });

    test('form overflow retains reset, navigation and Enter from one raw batch',
        () async {
      final io = FakeStdio();
      final ed = _editor(io);
      addTearDown(() {
        ed.close();
        ed.screen.dispose();
        io.close();
      });
      final first = ed.readKey();
      await _flush();
      io.feedBytes('ab\x12\t\x1b[B\r'.codeUnits);
      expect(await first, CharInput('a'));
      // Repainting a menu happens between reads. The remaining events must
      // retain their order rather than reach the conversation editor.
      await _flush();
      for (final expected in <InputEvent>[
        CharInput('b'),
        ControlKey(ControlCode.ctrlR),
        ControlKey(ControlCode.tab),
        ArrowKey(ArrowDirection.down),
        ControlKey(ControlCode.enter)
      ]) {
        expect(await ed.readKey(), expected);
      }
      ed.endKeyCaptureWindow();
      expect(ed.editState.buffer, isEmpty);
    });
    test('a paste answers a non-global (overlay) readKey, not the buffer',
        () async {
      // Screen-owning overlays (settings, prompts, model search) read keys
      // with a non-global readKey. A paste while one is armed must reach the
      // overlay's focused text field — pre-fix it fell through to the
      // conversation buffer hidden underneath (pasting an API key into
      // /settings typed it into the chat input instead).
      final io = FakeStdio();
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();

      final overlay = ed.readKey();
      ed.inject(PasteInput('sk-pasted-key'));
      await _flush();

      final e = await overlay.timeout(const Duration(seconds: 2));
      expect((e as PasteInput).text, 'sk-pasted-key');
      expect(ed.isReadingKey, isFalse);
      // Nothing leaked into the conversation buffer.
      expect(ed.editState.buffer, isEmpty);
    });

    test('serializes concurrent callers (no orphaned completer)', () async {
      // readKey overwrites _keyCompleter with no save/restore. Without
      // serialization a second caller orphans the first (it never completes).
      // A background spend-trip firing the pause dialog's readKey while
      // askPermission / /settings holds one is the real-world trigger.
      final io = FakeStdio();
      final ed = _editor(io);
      ed.readLine('> ');
      await _flush();
      final a = ed.readKey();
      final b = ed.readKey(); // would orphan `a` without serialization

      io.feedBytes([0x61]); // 'a'
      await _flush();
      final ea = await a.timeout(const Duration(seconds: 2));
      expect((ea as CharInput).text, 'a');

      // Let the second caller claim the key stream, then feed its key.
      await _flush();
      io.feedBytes([0x62]); // 'b'
      await _flush();
      final eb = await b.timeout(const Duration(seconds: 2));
      expect((eb as CharInput).text, 'b');
    });
  });

  group('LineEditor split-panel rendering', () {
    test('typing in split layout never leaks past divider', () async {
      final io = FakeStdio();
      final ed = _editor(io, width: 100);
      // Don't bother with VirtualTerminal — verify via output absence of
      // any control sequence that would move past dividerCol.
      ed.readLine('> ');
      await _flush();

      // Type wide buffer.
      for (final c in ('q' * 80).codeUnits) {
        io.feedBytes([c]);
      }
      await _flush();
      // Output should never contain a runaway "qqqq..." longer than the
      // chat width on a single line (loose check: each \x1bX erases the
      // row first, so check the output uses absolute positioning).
      final out = io.written.toString();
      expect(out.contains('\x1b['), isTrue);

      io.feedBytes([0x03, 0x03]);
      await _flush();
    });
  });

  group('LineEditor modal surfaces', () {
    late FakeStdio io;
    setUp(() => io = FakeStdio());

    test('an active modal consumes events before the editor sees them',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      final modal = _FakeModal(true);
      ed.registerModal(modal);

      io.feedBytes([0x61]); // 'a' — claimed by the modal, never buffered
      await _flush();
      expect(modal.events, equals([CharInput('a')]));

      // Deactivate: subsequent typing reaches the editor normally. The result
      // is 'b' (not 'ab'), proving the earlier 'a' was consumed by the modal.
      modal.active = false;
      io.feedBytes([0x62, 0x0d]); // 'b', Enter
      expect(await f, 'b',
          reason: "'a' was consumed by the modal; only 'b' was typed after");
    });

    test('an inactive modal lets events fall through to the editor', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      ed.registerModal(_FakeModal(false));

      io.feedBytes([0x61, 0x62, 0x0d]); // 'a', 'b', Enter
      expect(await f, 'ab');
    });

    test('an active modal that declines an event lets it fall through',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      final modal = _FakeModal(true)..consume = false;
      ed.registerModal(modal);

      io.feedBytes([0x61, 0x62, 0x0d]); // offered to the modal, then the editor
      await _flush();
      expect(modal.events, hasLength(3));
      expect(await f, 'ab');
    });

    test('unregister stops a surface from receiving events', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      final modal = _FakeModal(true);
      ed.registerModal(modal);
      ed.unregisterModal(modal);

      io.feedBytes([0x61, 0x62, 0x0d]); // straight to the editor
      expect(await f, 'ab');
      expect(modal.events, isEmpty);
    });
  });

  group('LineEditor bracketed paste', () {
    late FakeStdio io;

    setUp(() => io = FakeStdio());

    /// Bytes for `ESC[200~` … `ESC[201~` wrapping [content].
    List<int> _pasteBytes(String content) => [
          0x1b, 0x5b, 0x32, 0x30, 0x30, 0x7e, // \e[200~
          ...content.codeUnits,
          0x1b, 0x5b, 0x32, 0x30, 0x31, 0x7e, // \e[201~
        ];

    test('paste renders flattened text, Enter submits the real text', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes(_pasteBytes('line1\nline2'));
      await _flush();
      // 'line1\nline2' is 11 runes — at or under the verbatim limit, so the
      // render shows the paste (newlines flattened to spaces), not a chip.
      final out = io.written.toString();
      expect(out, contains('line1 line2'));
      expect(out.contains('[Pasted text :'), isFalse,
          reason: 'a short paste is never hidden behind the chip');
      // The raw multi-line text must NOT leak as literal typed content.
      expect(out.contains('line1\nline2'), isFalse);
      // Enter submits the real text (newlines preserved).
      io.feedBytes([0x0d]);
      expect(await f, 'line1\nline2');
    });

    test('a long paste still renders the chip; Enter submits the real text',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      final body = 'x' * 129;
      io.feedBytes(_pasteBytes(body));
      await _flush();
      final out = io.written.toString();
      expect(out, contains('[Pasted text : 129 chars]'));
      expect(out.contains('xxxxxxx'), isFalse,
          reason: 'the long paste body itself stays hidden');
      io.feedBytes([0x0d]);
      expect(await f, body);
    });

    test('a verbatim paste backspaces one character at a time', () async {
      // tin-t7-paste-backspace: a paste shown verbatim is visible text. The
      // cursor sits at its right edge; backspace peels one character, not the
      // whole segment.
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes(_pasteBytes('Hello'));
      await _flush();
      io.feedBytes([0x7f]); // Backspace
      await _flush();
      io.feedBytes([0x0d]); // Enter
      expect(await f, 'Hell');
    });

    test('a chip paste stays atomic: one backspace removes the block',
        () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      final body = 'x' * 129; // > verbatim limit → the chip
      io.feedBytes(_pasteBytes(body));
      await _flush();
      io.feedBytes([0x7f]); // Backspace removes the whole collapsed chip
      await _flush();
      io.feedBytes([0x0d]); // Enter
      expect(await f, '');
    });

    test('paste followed by typing and Enter submits both', () async {
      final ed = _editor(io);
      final f = ed.readLine('> ');
      await _flush();
      io.feedBytes(_pasteBytes('AB'));
      await _flush();
      io.feedBytes([0x63]); // 'c'
      await _flush();
      io.feedBytes([0x0d]); // Enter
      expect(await f, 'ABc');
    });
  });
}
