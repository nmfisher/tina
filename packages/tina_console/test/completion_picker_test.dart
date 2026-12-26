import 'dart:async';
import 'package:tina_console/tina_console.dart';
import 'package:test/test.dart';

import 'stdio_fake.dart';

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

class _DeferredProvider implements CompletionProvider {
  final pending = Completer<List<String>>();
  @override
  Future<List<String>> complete(String query) =>
      query.isEmpty ? Future.value(['/explore', '/exit']) : pending.future;
}

void main() {
  group('CompletionPicker logic', () {
    late FakeStdio io;
    late Screen screen;
    late CompletionPicker picker;

    setUp(() {
      io = FakeStdio();
      screen = Screen(
        io: io,
        layout: ScreenLayout.fromSize(120, 30),
        ansi: AnsiCapable.yes,
      );
      screen.redrawFrame();
      io.written.clear();
      picker = CompletionPicker(screen);
    });

    tearDown(() => picker.dispose());

    test('shouldTrigger requires provider, @ char, and word boundary', () {
      expect(picker.shouldTrigger(0x40, '', 0), isFalse,
          reason: 'no provider yet');
      picker.provider = _StaticProvider(['a']);
      expect(picker.shouldTrigger(0x40, '', 0), isTrue);
      expect(picker.shouldTrigger(0x40, 'foo', 3), isFalse,
          reason: 'cursor mid-word');
      expect(picker.shouldTrigger(0x40, 'foo ', 4), isTrue,
          reason: 'cursor after space');
      expect(picker.shouldTrigger(0x41, '', 0), isFalse, reason: 'wrong key');
    });

    test('open and closeState toggle active', () {
      picker.provider = _StaticProvider(['a']);
      expect(picker.isActive, isFalse);
      picker.open(0);
      expect(picker.isActive, isTrue);
      picker.closeState();
      expect(picker.isActive, isFalse);
    });

    test('paging stays in the visible results and clamps at both ends',
        () async {
      picker.provider = _StaticProvider(List.generate(19, (i) => 'file$i'));
      picker.open(0);
      await picker.refresh('@', 1);
      picker.page(down: true);
      expect(picker.accept('@', 1)?.text, '@file8');
      for (var i = 0; i < 4; i++) picker.page(down: true);
      expect(picker.accept('@', 1)?.text, '@file18');
      for (var i = 0; i < 4; i++) picker.page(down: false);
      expect(picker.accept('@', 1)?.text, '@file0');
    });

    test('refresh resolves results and renders', () async {
      picker.provider = _StaticProvider(['alpha', 'beta']);
      picker.open(0);
      await picker.refresh('@', 1);
      // Output should mention alpha and beta.
      final out = io.written.toString();
      expect(out.contains('alpha'), isTrue);
      expect(out.contains('beta'), isTrue);
    });

    test('accept never replaces newer input with a stale command selection',
        () async {
      final provider = _DeferredProvider();
      final command =
          CompletionPicker.commandPicker(screen, provider: provider);
      addTearDown(command.dispose);
      command.open(0);
      await command.refresh('/', 1);
      expect(command.accept('/', 1)?.text, '/explore ');
      expect(command.accept('/exit', 5), isNull);

      final refresh = command.refresh('/exit', 5);
      expect(command.accept('/exit', 5), isNull);
      provider.pending.complete(['/exit']);
      await refresh;
      expect(command.accept('/exit', 5)?.text, '/exit ');
    });

    test('navigate selects different item', () async {
      picker.provider = _StaticProvider(['x', 'y', 'z']);
      picker.open(0);
      await picker.refresh('@', 1);
      picker.navigateDown();
      final accepted = picker.accept('@', 1);
      expect(accepted?.text, '@y');
    });

    test('navigation scrolls beyond eight rows and wraps over every result',
        () async {
      final files = [for (var i = 0; i < 25; i++) 'file_$i.dart'];
      picker.provider = _StaticProvider(files);
      picker.open(0);
      await picker.refresh('@', 1);
      for (var i = 1; i < files.length; i++) {
        io.written.clear();
        picker.navigateDown();
        expect(picker.accept('@', 1)?.text, '@${files[i]}');
        expect(io.written.toString(), contains(files[i]),
            reason: 'selection must remain visible');
      }
      picker.navigateDown();
      expect(picker.accept('@', 1)?.text, '@${files.first}');
      io.written.clear();
      picker.navigateUp();
      expect(picker.accept('@', 1)?.text, '@${files.last}');
      expect(io.written.toString(), contains(files.last));
      await picker.refresh('@file_2', 7);
      expect(picker.accept('@file_2', 7)?.text, '@${files.first}',
          reason: 'a changed query resets selection and scroll');
    });

    test('short terminals keep every selected result visible after resize',
        () async {
      final files = [for (var i = 0; i < 12; i++) 'file_$i.dart'];
      picker.provider = _StaticProvider(files);
      picker.open(0);
      await picker.refresh('@', 1);
      for (var i = 0; i < 6; i++) picker.navigateDown();
      screen.resize(ScreenLayout.fromSize(80, 6));
      for (var i = 7; i < files.length; i++) {
        io.written.clear();
        picker.navigateDown();
        expect(picker.accept('@', 1)?.text, '@${files[i]}');
        expect(io.written.toString(), contains(files[i]));
      }
    });

    test('accept returns replacement range', () async {
      picker.provider = _StaticProvider(['lib/main.dart']);
      picker.open(0);
      await picker.refresh('@', 1);
      final r = picker.accept('@', 1);
      expect(r?.start, 0);
      expect(r?.end, 1);
      expect(r?.text, '@lib/main.dart');
    });

    test(
        'filename controls cannot move the cursor; acceptance retains the path',
        () async {
      const file = 'folder/a\n\t\x1b[31m😀.dart';
      picker.provider = _StaticProvider([file]);
      picker.open(0);
      io.written.clear();
      await picker.refresh('@', 1);
      expect(io.written.toString(), contains(r'a\n\t'));
      expect(io.written.toString(), isNot(contains('a\n\t')));
      expect(io.written.toString(), isNot(contains('\x1b[31m😀')));
      expect(picker.accept('@', 1)?.text, '@$file');
    });

    test('onError fires when provider throws', () async {
      Object? caught;
      picker = CompletionPicker(screen, onError: (e, _) => caught = e);
      picker.provider = _ThrowingProvider();
      picker.open(0);
      await picker.refresh('@', 1);
      expect(caught, isStateError);
    });

    test('stale refresh is ignored when generation changed', () async {
      picker.provider = _StaticProvider(['old']);
      picker.open(0);
      final f1 = picker.refresh('@', 1);
      picker.closeState();
      final r = await f1;
      expect(r, isFalse);
    });

    test('queryFromBuffer extracts text after anchor', () {
      picker.provider = _StaticProvider([]);
      picker.open(3); // '@' at idx 3 in 'hi @foo'
      expect(picker.queryFromBuffer('hi @foo', 7), 'foo');
    });
  });

  group('CompletionPicker config knobs (command palette)', () {
    late FakeStdio io;
    late Screen screen;

    setUp(() {
      io = FakeStdio();
      screen = Screen(
        io: io,
        layout: ScreenLayout.fromSize(120, 30),
        ansi: AnsiCapable.yes,
      );
      screen.redrawFrame();
      io.written.clear();
    });

    /// A `/` picker: opens only at the start of an empty line, accepts the
    /// result verbatim (results already carry the slash) plus a trailing space.
    CompletionPicker commandPicker() => CompletionPicker.commandPicker(
          screen,
          provider: _StaticProvider(['/help', '/exit', '/clear']),
        );

    test('defaults preserve the @ picker exactly', () async {
      final at =
          CompletionPicker(screen, provider: _StaticProvider(['p.dart']));
      expect(at.shouldTrigger(0x40, '', 0), isTrue);
      expect(at.shouldTrigger(0x40, 'foo ', 4), isTrue);
      expect(at.shouldTrigger(0x40, 'foo', 3), isFalse);
      at.open(0);
      await at.refresh('@', 1);
      expect(at.accept('@', 1)?.text, '@p.dart');
      at.dispose();
    });

    test('/ trigger fires only at the start of an empty line', () {
      final p = commandPicker();
      expect(p.shouldTrigger(0x2f, '', 0), isTrue,
          reason: 'empty buffer, column 0');
      expect(p.shouldTrigger(0x2f, 'hi', 2), isFalse,
          reason: 'not at the start');
      expect(p.shouldTrigger(0x2f, 'hi ', 3), isFalse,
          reason: 'after whitespace but not at the start');
      expect(p.shouldTrigger(0x40, '', 0), isFalse, reason: 'wrong trigger');
      p.dispose();
    });

    test('accept yields the command plus a trailing space (no double slash)',
        () async {
      final p = commandPicker();
      p.open(0);
      await p.refresh('/', 1);
      final r = p.accept('/', 1);
      expect(r?.start, 0);
      expect(r?.end, 1);
      expect(r?.text, '/help ');
      p.dispose();
    });

    test('commands scroll across every result even when maxRows is small',
        () async {
      final commands = [for (var i = 0; i < 13; i++) '/cmd$i'];
      final p = CompletionPicker(
        screen,
        trigger: 0x2f,
        shouldOpen: (_, __) => true,
        prependTriggerOnAccept: false,
        maxRows: 4,
        provider: _StaticProvider(commands),
      );
      p.open(0);
      await p.refresh('/', 1);
      for (var i = 0; i < 12; i++) {
        p.navigateDown();
      }
      expect(p.accept('/', 1)?.text, commands.last,
          reason: 'reached item 12 — beyond the default 8-row cap');
      p.navigateDown(); // wraps back to the first
      expect(p.accept('/', 1)?.text, commands.first);
      p.dispose();
    });
  });
}
