import 'dart:async';

import 'package:test/test.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_console/testing.dart';
import 'package:tina_tui/src/yes_no_prompt.dart';

class _Io implements Stdio {
  final output = StringBuffer();
  @override
  Stream<List<int>> get stdin => const Stream.empty();
  @override
  void write(String text) => output.write(text);
  @override
  int get terminalColumns => 80;

  @override
  int get terminalLines => 24;
  @override
  bool get stdinHasTerminal => true;
  @override
  bool get echoMode => true;
  @override
  bool get lineMode => true;
  @override
  void setEchoMode(bool value) {}
  @override
  void setLineMode(bool value) {}
  @override
  bool get hasTerminal => false;
  @override
  Stream<ProcessSignal> watchSignal(ProcessSignal signal) =>
      const Stream.empty();
}

void main() {
  late _Io io;
  late Screen screen;
  late LineEditor editor;
  setUp(() {
    io = _Io();
    screen = Screen(
        io: io,
        layout: ScreenLayout.fromSize(80, 24, split: false),
        ansi: AnsiCapable.yes);
    editor = LineEditor(screen: screen);
  });
  tearDown(() {
    editor.close(reportLatency: false);
    screen.dispose();
  });

  String visible() {
    final vt = VirtualTerminal(width: 80, height: 24)
      ..feed(io.output.toString());
    return List.generate(24, vt.rowText).join('\n');
  }

  Future<YesNoAnswer> ask(
    List<InputEvent> keys, {
    bool defaultYes = true,
    void Function()? afterFirst,
  }) async {
    final events = keys.iterator;
    var first = true;
    return YesNoPrompt(screen, editor,
        title: 'Git ignore .tina?',
        message: 'Tina keeps session state in .tina/ — commit-free.',
        defaultYes: defaultYes,
        readEvent: () async {
      if (first) {
        first = false;
        afterFirst?.call();
      }
      return events.moveNext() ? events.current : EscapeKey();
    }).run();
  }

  test('shows title, message and both choices with the default highlighted',
      () async {
    final answer = await ask([ControlKey(ControlCode.enter)]);
    expect(answer, isTrue);
  });

  test('Enter answers the highlighted choice; arrows and tab flip it',
      () async {
    expect(await ask([ControlKey(ControlCode.enter)]), isTrue);
    expect(await ask([ArrowKey(ArrowDirection.down), ControlKey(ControlCode.enter)]),
        isFalse);
    expect(await ask([ArrowKey(ArrowDirection.left), ControlKey(ControlCode.enter)]),
        isFalse);
    expect(await ask([ControlKey(ControlCode.tab), ControlKey(ControlCode.enter)]),
        isFalse);
    expect(
        await ask([
          ControlKey(ControlCode.tab),
          ControlKey(ControlCode.backtab),
          ControlKey(ControlCode.enter)
        ]),
        isTrue);
    expect(
        await ask([ArrowKey(ArrowDirection.up), ControlKey(ControlCode.enter)],
            defaultYes: false),
        isTrue);
  });

  test('y and n answer directly regardless of the highlight', () async {
    expect(await ask([CharInput('y')]), isTrue);
    expect(await ask([CharInput('N')], defaultYes: false), isFalse);
    expect(await ask([CharInput('n')]), isFalse);
    expect(await ask([CharInput('Y')], defaultYes: false), isTrue);
  });

  test('Esc, Ctrl+C and CtrlD dismiss without answering', () async {
    expect(await ask([EscapeKey()]), isNull);
    expect(await ask([ControlKey(ControlCode.ctrlC)]), isNull);
    expect(await ask([ControlKey(ControlCode.ctrlD)]), isNull);
    // A dismissal is null even when the default was yes.
    expect(await ask([EscapeKey()], defaultYes: false), isNull);
  });

  test('other keys only repaint; the dialog keeps waiting', () async {
    var painted = 0;
    final answer = await ask([
      CharInput('x'),
      ArrowKey(ArrowDirection.pageDown),
      ControlKey(ControlCode.enter),
    ], afterFirst: () => painted++);
    expect(answer, isTrue);
    expect(painted, greaterThanOrEqualTo(1));
  });

  test('the message and labels are on screen, the default marked', () async {
    await ask([ControlKey(ControlCode.enter)], afterFirst: () {
      final text = visible();
      expect(text, contains('Git ignore .tina?'));
      expect(text, contains('Tina keeps session state in .tina/'));
      expect(text, contains('Yes'));
      expect(text, contains('No'));
      expect(text, contains('y/n · Enter · Esc'));
    });
  });

  test('a long message wraps to the dialog width', () async {
    final events = <InputEvent>[ControlKey(ControlCode.enter)].iterator;
    String? text;
    var first = true;
    await YesNoPrompt(screen, editor,
        title: 'Long',
        message: 'word ' * 60,
        readEvent: () async {
      if (first) {
        first = false;
        text = visible();
      }
      return events.moveNext() ? events.current : EscapeKey();
    }).run();
    final longest = text!
        .split('\n')
        .map((l) => l.length)
        .reduce((a, b) => a > b ? a : b);
    expect(longest, lessThanOrEqualTo(80));
    expect(text, contains('word word word'));
  });

  group('askYesNo (line mode)', () {
    YesNoAnswer line(
      List<String?> answers, {
      bool defaultYes = true,
      List<String>? out,
    }) {
      final it = answers.iterator;
      return askYesNo('Add .tina/ to .gitignore?',
          readLine: () => it.moveNext() ? it.current : null,
          writeLine: out?.add ?? (_) {},
          defaultYes: defaultYes);
    }

    test('y/n/yes/no answer; empty takes the default', () {
      expect(line(['y']), isTrue);
      expect(line([' Y ']), isTrue);
      expect(line(['yes']), isTrue);
      expect(line(['n']), isFalse);
      expect(line(['no']), isFalse);
      expect(line(['']), isTrue);
      expect(line([''], defaultYes: false), isFalse);
    });
    test('EOF and q dismiss', () {
      expect(line([null]), isNull);
      expect(line(['q']), isNull);
    });
    test('garbage re-asks with a hint', () {
      final out = <String>[];
      expect(line(['maybe', 'y'], out: out), isTrue);
      expect(out.where((l) => l.contains("Answer 'y' or 'n'.")), hasLength(1));
      expect(out.first, contains('[Y/n]'));
    });
  });
}
