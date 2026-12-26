import 'dart:async';

import 'package:test/test.dart';
import 'package:tina_approvals/tina_approvals.dart';
import 'package:tina_approvals_tui/tina_approvals_tui.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_console/testing.dart';

class Io implements Stdio {
  final input = StreamController<List<int>>(sync: true);
  final output = StringBuffer();
  void feed(String value) => input.add(value.codeUnits);
  @override
  Stream<List<int>> get stdin => input.stream;
  @override
  void write(String value) => output.write(value);
  @override
  int get terminalColumns => 80;
  @override
  bool get hasTerminal => false;
  @override
  Stream<ProcessSignal> watchSignal(ProcessSignal s) => const Stream.empty();

  // The stack widened Stdio for the native TUI; inert defaults here.
  @override
  bool get echoMode => false;
  @override
  bool get lineMode => false;
  @override
  void setEchoMode(bool enabled) {}
  @override
  void setLineMode(bool enabled) {}
  @override
  bool get stdinHasTerminal => false;
  @override
  int get terminalLines => 24;
}

Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 30));

/// Pump ticks until [ready] holds, failing after [limit]. A fixed sleep
/// guesses how long a render takes; on a cold CI JIT the first pass
/// through a view can outrun 30ms, so waits for rendered state settle
/// here instead (the assertions that follow are unchanged).
///
/// [describe] feeds the failure message: this failure has reproduced in
/// three consecutive CI runs while passing every local configuration
/// (orderings, scrubbed env, CPU load — see ticket commit 14), so the
/// dump is the diagnostic instrument: it names the state the next CI
/// log needs to explain.
Future<void> pumpUntil(bool Function() ready,
    {Duration limit = const Duration(seconds: 5),
    String Function()? describe}) async {
  final deadline = DateTime.now().add(limit);
  while (!ready()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not reached within $limit'
          '${describe == null ? '' : ' — ${describe()}'}');
    }
    await tick();
  }
}

String _cursorDiagnostics(ApprovalView ui, Io io) {
  final review = ui.asker?.currentPatternReview;
  final output = io.output.toString();
  final shows = '\x1b[?25h'.allMatches(output).length;
  final hides = '\x1b[?25l'.allMatches(output).length;
  final state = review == null
      ? 'none'
      : 'open reviewing=${review.reviewing} '
          'buffer=${review.input.buffer}';
  return 'review=$state '
      'cursor-bytes(show=$shows hide=$hides) '
      'output-length=${output.length}';
}

class RecordingChannel implements ApprovalChannel {
  RecordingChannel(this.inner);
  final ApprovalChannel inner;
  final tickets = <ApprovalTicket>[];
  @override
  Future<void> deliver(ApprovalTicket ticket) {
    tickets.add(ticket);
    return inner.deliver(ticket);
  }
}

void main() {
  late Io io;
  late Screen screen;
  late LineEditor editor;
  late ApprovalView ui;
  late AttachmentApprovalChannel channel;
  late ApprovalsPlugin service;
  setUp(() {
    io = Io();
    screen =
        Screen(io: io, layout: ScreenLayout.fromSize(80, 24, split: false));
    editor = LineEditor(screen: screen, escapeTimeout: Duration.zero);
    channel = AttachmentApprovalChannel();
    ui = ApprovalView(channel.interaction)
      ..attachConsole(ConsoleContext(screen: screen, editor: editor));
    service = ApprovalsPlugin(channel: channel);
  });
  tearDown(() {
    service.closeSession();
    ui.detachConsole();
    channel.closeSession();
    editor.close(reportLatency: false);
    screen.dispose();
    unawaited(io.input.close());
  });

  VirtualTerminal visible() =>
      VirtualTerminal(width: screen.layout.width, height: screen.layout.height)
        ..feed(io.output.toString());
  String all() =>
      List.generate(screen.layout.height, visible().rowText).join('\n');
  String input() => visible().rowText(screen.input.bounds.row);
  Future<ApprovalDecision> ask(
          {ApprovalKind kind = ApprovalKind.confirmation}) =>
      service.request(
          operation: 'Send message?',
          target: '/tmp/outside',
          reason:
              'Your message contains grok, this is a no-no. Are you sure you want to proceed?',
          kind: kind);

  test(
      'two views keep regex drafts independent and detaching leaves the sibling question',
      () async {
    final otherIo = Io();
    final otherScreen = Screen(
        io: otherIo, layout: ScreenLayout.fromSize(80, 24, split: false));
    final otherEditor =
        LineEditor(screen: otherScreen, escapeTimeout: Duration.zero);
    final other = ApprovalView(channel.interaction)
      ..attachConsole(ConsoleContext(screen: otherScreen, editor: otherEditor));
    addTearDown(() {
      other.detachConsole();
      otherEditor.close(reportLatency: false);
      otherScreen.dispose();
      unawaited(otherIo.input.close());
    });
    final pending = service.request(
        operation: 'run command',
        target: 'head -n2',
        reason: 'execute',
        details: {'command_pattern_target': 'head -n2'},
        onCommandPattern: (_) => fail('the sibling allows only once'));
    await tick();
    expect(other.asker!.current!.id, ui.asker!.current!.id);
    io.feed('ae');
    await tick();
    expect(ui.asker!.currentPatternReview, isNotNull);
    expect(other.asker!.currentPatternReview, isNull);
    ui.detachConsole();
    await tick();
    expect(channel.interaction.pending, hasLength(1));
    otherIo.feed('y');
    expect(await pending, ApprovalDecision.allow);
    await tick();
    expect(other.asker!.current, isNull);
  });

  test('approval releases input before the tool receives its decision',
      () async {
    final decision = ask();
    final received = decision.then((value) {
      expect(editor.isReadingKey, false,
          reason:
              'tool startup and its shortcuts must run after input releases');
      return value;
    });
    await tick();
    io.feed('y');
    expect(await received, ApprovalDecision.allow);
  });

  test(
      'regex choice asks model, edits without shortcuts, reviews then saves workspace scope',
      () async {
    service.closeSession();
    ui.detachConsole();
    channel.closeSession();
    var suggestions = 0;
    const pattern = r'dart test sometest \| head -n[0-9]+';
    channel = AttachmentApprovalChannel(
        suggestCommandPattern: (request, cancelled) async {
      suggestions++;
      return (
        pattern: pattern,
        explanation: 'Only line count varies.',
        failure: null
      );
    });
    ui = ApprovalView(channel.interaction)
      ..attachConsole(ConsoleContext(screen: screen, editor: editor));
    service = ApprovalsPlugin(channel: channel);
    final line = editor.readLine('model > ');
    io.feed('draft');
    await tick();
    String? saved;
    var answered = false;
    final decision = service.request(
        operation: 'run command',
        target: 'dart test sometest | head -n2',
        reason: 'execute',
        details: {
          'command_pattern_target': 'dart test sometest | head -n2',
          'persistent_command_pattern': true,
        },
        onCommandPattern: (value) => saved = value);
    unawaited(decision.then((_) => answered = true));
    await tick();
    expect(suggestions, 0);
    io.feed('ae');
    await tick();
    expect(suggestions, 1);
    expect(ui.asker!.currentPatternReview!.input.buffer, pattern);
    // The cursor bytes land with the review input's first settled frame —
    // wait for them instead of assuming one tick is enough (CI run
    // 43998943385 failed exactly here on a cold runner).
    await pumpUntil(() => visible().cursorVisible,
        describe: () => _cursorDiagnostics(ui, io));
    expect(visible().cursorVisible, true);
    io.feed(
        '\x15\x1b[200~$pattern\x1b[201~'); // Clear and paste into regex field.
    await tick();
    expect(ui.asker!.currentPatternReview!.input.buffer, pattern);
    expect(answered, false);
    io.feed('\r');
    await tick();
    expect(all(), contains('Review always-approve regex'));
    await pumpUntil(() => !visible().cursorVisible,
        describe: () => _cursorDiagnostics(ui, io));
    expect(visible().cursorVisible, false);
    expect(saved, isNull);
    expect(answered, false);
    io.feed('\x1b[B\r');
    expect(await decision, ApprovalDecision.allowWorkspace);
    expect(saved, pattern);
    await tick();
    expect(editor.editState.buffer, 'draft');
    expect(input(), contains('model > draft'));
    io.feed('\r');
    expect(await line, 'draft');
  });

  test(
      'Escape backs out of regex editor and cancellation discards the suggestion',
      () async {
    final pending = service.request(
        operation: 'run command',
        target: 'head -n2',
        reason: 'execute',
        details: {'command_pattern_target': 'head -n2'},
        onCommandPattern: (_) => fail('must not save'));
    await tick();
    io.feed('ae');
    await tick();
    expect(ui.asker!.currentPatternReview, isNotNull);
    io.feed('\x1b');
    await tick();
    expect(ui.asker!.currentPatternReview, isNull);
    expect(ui.asker!.current, isNotNull);
    io.feed('n');
    expect(await pending, ApprovalDecision.deny);
  });

  test(
      'prefix option asks the prefix suggester; cancel stores nothing, accept saves the rule',
      () async {
    service.closeSession();
    ui.detachConsole();
    channel.closeSession();
    var exact = 0, prefixes = 0;
    const prefixPattern = r'git log[^\n;&|`$()]*';
    channel = AttachmentApprovalChannel(
        suggestCommandPattern: (request, cancelled) async {
      exact++;
      return (pattern: 'never', explanation: null, failure: null);
    }, suggestCommandPrefix: (request, cancelled) async {
      prefixes++;
      return (
        pattern: prefixPattern,
        explanation: 'Arguments after git log vary.',
        failure: null
      );
    });
    ui = ApprovalView(channel.interaction)
      ..attachConsole(ConsoleContext(screen: screen, editor: editor));
    service = ApprovalsPlugin(channel: channel);
    String? saved;
    var answered = false;
    final decision = service.request(
        operation: 'run command',
        target: 'git log --oneline',
        reason: 'execute',
        details: {
          'command_pattern_target': 'git log --oneline',
          'persistent_command_pattern': true,
        },
        onCommandPattern: (value) => saved = value);
    unawaited(decision.then((_) => answered = true));
    await tick();
    io.feed('ab');
    await tick();
    expect(exact, 0,
        reason: 'the prefix option never consults the full-command suggester');
    expect(prefixes, 1);
    expect(ui.asker!.currentPatternReview!.input.buffer, prefixPattern);
    expect(all(), contains('Edit starting-with approval regex'));
    expect(saved, isNull);
    expect(answered, false);
    io.feed('\x1b'); // back out of the review
    await tick();
    expect(ui.asker!.currentPatternReview, isNull);
    expect(saved, isNull);
    expect(answered, false,
        reason: 'cancel leaves the pending request unanswered');
    io.feed('b\r'); // reopen, then Enter reviews the rule
    await tick();
    io.feed('\x1b[B\r'); // workspace scope accepts it
    expect(await decision, ApprovalDecision.allowWorkspace);
    expect(saved, prefixPattern);
    await tick();
    expect(ui.asker!.current, isNull);
  });

  test('alerts once per presented approval, including queued questions',
      () async {
    screen.enterAltScreen();
    io.output.clear();
    final first = ask(kind: ApprovalKind.permission);
    final second = ask();
    await tick();
    expect('\x07'.allMatches(io.output.toString()), hasLength(1));
    ui.repaintConsole();
    io.feed('\x1b[B\t');
    await tick();
    screen.resize(ScreenLayout.fromSize(100, 30, split: false));
    ui.repaintConsole();
    expect('\x07'.allMatches(io.output.toString()), hasLength(1));
    io.feed('a\r');
    expect(await first, ApprovalDecision.allowAlways);
    await tick();
    expect('\x07'.allMatches(io.output.toString()), hasLength(2));
    service.closeSession();
    expect(await second, ApprovalDecision.deny);
    await tick();
    ui.repaintConsole();
    expect('\x07'.allMatches(io.output.toString()), hasLength(2));
  });

  test('batched arrows and Enter save Always without answering the next prompt',
      () async {
    final first = ask(kind: ApprovalKind.permission);
    final second = ask(kind: ApprovalKind.permission);
    await tick();
    io.feed('\x1b[B\x1b[B\r\r\r');
    expect(await first.timeout(const Duration(seconds: 1)),
        ApprovalDecision.allowAlways);
    var answered = false;
    unawaited(second.then((_) => answered = true));
    await tick();
    expect(answered, false,
        reason: 'extra Enter belongs to the completed dialog');
    expect(ui.asker!.current, isNotNull);
    io.feed('n');
    expect(await second, ApprovalDecision.deny);
  });

  test('cancelling a dialog discards its batched controls before the next ask',
      () async {
    service.closeSession();
    final recording = RecordingChannel(channel);
    service = ApprovalsPlugin(channel: recording);
    final first = ask(kind: ApprovalKind.permission);
    final second = ask(kind: ApprovalKind.permission);
    await tick();
    recording.tickets.first.respond(ApprovalDecision.deny);
    io.feed('\x1b[B\r');
    expect(await first, ApprovalDecision.deny);
    var answered = false;
    unawaited(second.then((_) => answered = true));
    await tick();
    expect(answered, false);
    expect(ui.asker!.current, isNotNull);
    io.feed('n');
    expect(await second, ApprovalDecision.deny);
  });

  for (final size in [(80, 10), (80, 24), (120, 30)]) {
    test('Yes/No replaces the input and restores the draft at $size', () async {
      screen.resize(ScreenLayout.fromSize(size.$1, size.$2, split: false));
      screen.chat.writeln('Previous conversation');
      final line = editor.readLine('test-model > ');
      io.feed('draft');
      await tick();
      expect(input(), contains('test-model > draft'));
      final decision = ask();
      await tick();
      expect(input(), contains('[n] No'));
      expect(all(), contains('❯ [y] Yes'));
      expect(input(), isNot(contains('test-model')));
      expect(input(), isNot(contains('draft')));
      expect(visible().cursorVisible, isFalse);
      screen.chat.writeln('Background update while awaiting an answer');
      screen.input.repaint();
      ui.repaintConsole();
      expect(visible().cursorVisible, isFalse,
          reason: 'background output must not reveal the chat cursor');
      final vt = visible();
      final above =
          List.generate(screen.input.bounds.row, vt.rowText).join('\n');
      expect(above, contains('Your message contains grok'));
      io.feed('\x1b[C'); // right selects No
      await tick();
      expect(input(), contains('❯ [n] No'));
      expect(all(), contains('  [y] Yes'));
      io.feed('\r');
      expect(await decision, ApprovalDecision.deny);
      await tick();
      expect(input(), contains('test-model > draft'));
      final restored = visible();
      expect(restored.cursorVisible, isTrue);
      expect(restored.cursorRow, screen.input.bounds.row);
      expect(List.generate(screen.layout.height, restored.rowText).join('\n'),
          contains('Previous conversation'));
      expect(editor.editState.buffer, 'draft');
      io.feed('\r');
      expect(await line, 'draft');
    });
  }

  test('Escape leaves details and Remember one level at a time', () async {
    final decision = ask(kind: ApprovalKind.permission);
    await tick();
    var cancelled = false;
    editor.onCancelRequest = () => cancelled = true;
    io.feed('a');
    await tick();
    io.feed('\t');
    await tick();
    expect(all(), contains('Esc back'));
    io.feed('\x1b');
    await tick();
    expect(ui.asker!.currentDialog?.hasParent, isTrue);
    io.feed('\x1b');
    await tick();
    expect(ui.asker!.currentDialog?.hasParent, isFalse);
    expect(cancelled, isFalse);
    io.feed('n');
    expect(await decision, ApprovalDecision.deny);
  });

  test('tool choices stay on the input row across resize and details',
      () async {
    final decision = ask(kind: ApprovalKind.permission);
    await tick();
    expect(input(), contains('[a] Remember…'));
    expect(all(), contains('❯ [y] allow once'));
    io.feed('\x1b[B');
    await tick();
    io.output.clear();
    screen.resize(ScreenLayout.fromSize(20, 6, split: false));
    ui.repaintConsole();
    expect(all(), contains('❯ [n] deny'));
    io.feed('\t');
    await tick();
    expect(ui.asker!.current, isNotNull);
    io.feed('\r'); // details back, never approval
    await tick();
    expect(all(), contains('❯ [n] deny'));
    io.output.clear();
    screen.resize(ScreenLayout.fromSize(120, 30, split: true));
    ui.repaintConsole();
    expect(all(), contains('❯ [n] deny'));
    io.feed('\x1b');
    expect(await decision, ApprovalDecision.deny);
    await tick();
    expect(input(), isNot(contains('[x]')));
    expect(visible().cursorVisible, isTrue);
  });

  test(
      'the dialog lifts the newest chat lines above itself instead of covering them',
      () async {
    // Fill the chat so the marker sits on the bottom content row.
    for (var i = 0; i < screen.layout.chat.height; i++) {
      screen.chat.writeln('filler $i');
    }
    screen.chat.writeln('Last agent message');
    await tick();
    int rowOf(String text) {
      final vt = visible();
      return List.generate(screen.layout.height, vt.rowText)
          .indexWhere((row) => row.contains(text));
    }

    expect(rowOf('Last agent message'), screen.input.bounds.row - 1,
        reason: 'without a dialog the newest line is the bottom content row');

    final decision = ask();
    await tick();
    final dialogBody = rowOf('Your message contains grok');
    expect(dialogBody, greaterThanOrEqualTo(0));
    expect(rowOf('Last agent message'), lessThan(dialogBody),
        reason: 'the newest chat line must sit above the dialog, not under it');

    io.feed('n');
    expect(await decision, ApprovalDecision.deny);
    await tick();
    expect(rowOf('Last agent message'), screen.input.bounds.row - 1,
        reason: 'answering releases the reservation and content returns down');
  });

  test('queued questions replace each other and detach restores the draft',
      () async {
    final line = editor.readLine('test-model > ');
    io.feed('draft');
    await tick();
    final first = ask();
    final second = ask(kind: ApprovalKind.permission);
    await tick();
    io.feed('\r');
    expect(await first, ApprovalDecision.allow);
    await tick();
    expect(all(), contains('❯ [y] allow once'));
    ui.detachConsole();
    var completed = false;
    unawaited(second.then((_) => completed = true));
    await tick();
    expect(completed, false, reason: 'the session owns the pending question');
    service.closeSession();
    expect(await second, ApprovalDecision.deny);
    await tick();
    expect(input(), contains('test-model > draft'));
    expect(visible().cursorVisible, isTrue);
    io.feed('\r');
    expect(await line, 'draft');
  });

  test('Escape releases approval keys so the next response submits', () async {
    final line = editor.readLine('test-model > ');
    final decision = ask(kind: ApprovalKind.permission);
    await tick();
    io.feed('\x1b');
    expect(await decision, ApprovalDecision.deny);
    await tick();
    io.feed('replacement response\r');
    expect(
        await line.timeout(const Duration(seconds: 1)), 'replacement response');
  });

  test('ending a busy input monitor cannot be undone by approval cleanup',
      () async {
    editor.beginCancelMonitor(() {}, onQueueSubmit: (_) {});
    final decision = ask(kind: ApprovalKind.permission);
    await tick();
    io.feed('\x1b');
    // The turn may finish before the approval's readKey cleanup microtask.
    editor.endInputCaptureWindow();
    final line = editor.readLine('test-model > ');
    expect(await decision, ApprovalDecision.deny);
    await tick();
    io.feed('replacement response\r');
    expect(
        await line.timeout(const Duration(seconds: 1)), 'replacement response');
  });

  test('external cancellation restores the input while the key read unwinds',
      () async {
    final line = editor.readLine('test-model > ');
    io.feed('draft');
    await tick();
    final decision = ask();
    await tick();
    service.closeSession();
    expect(await decision, ApprovalDecision.deny);
    await tick();
    expect(input(), contains('test-model > draft'));
    io.feed('\r');
    expect(await line, 'draft');
  });
}
