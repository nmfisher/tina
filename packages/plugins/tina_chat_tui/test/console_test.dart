import 'support/chat_fixture.dart';
import 'support/controls_fixture.dart';
import 'package:tina_host/tina_host.dart';
import 'dart:async';
import 'package:test/test.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_tools/tina_tools.dart';
import 'package:tina_chat_tui/tina_chat_tui.dart';
import 'package:tina_self_update/tina_self_update.dart';
import 'package:tina_console/testing.dart';

class Updates implements UpdateStatusSource {
  Updates({this.currentVersion = '0.9.0'});
  final notifications = StreamController<void>.broadcast();
  @override
  final String currentVersion;
  @override
  UpdateStatus status =
      const UpdateStatus(UpdatePhase.available, tag: 'v0.9.1');
  @override
  Stream<void> get changes => notifications.stream;
  @override
  Future<void> checkInBackground() async {}
}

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
  Stream<ProcessSignal> watchSignal(ProcessSignal s) => const Stream.empty();
}

class Mode implements ModeControl {
  @override
  PermissionMode mode = PermissionMode.ask;
}

class _Completions implements CompletionProvider {
  @override
  Future<List<String>> complete(String query) async => ['a.txt', 'b.txt'];
}

Future<void> tick() => Future<void>.delayed(const Duration(milliseconds: 30));
const call = ToolUse(id: 'a', name: 'bash', input: {'command': 'echo hello'});

class _Descriptions extends AgentPlugin {
  @override
  String get id => 'acme/descriptions';
  @override
  List<ToolSchema> get tools => [
        ToolSchema(
            name: 'third_party',
            description: 'Test',
            inputSchema: const {},
            describe: (input) => ToolDescription(
                title: 'Review notes', target: '${input['path']}'))
      ];
}

void main() {
  late Io io;
  late Screen screen;
  late LineEditor editor;
  late ConsoleContext context;
  late ChatView chat;
  late ModeView modes;
  late ModePlugin control;
  late SessionConnection modeConnection;
  setUp(() {
    io = Io();
    screen =
        Screen(io: io, layout: ScreenLayout.fromSize(80, 24, split: false));
    editor = LineEditor(screen: screen, escapeTimeout: Duration.zero);
    context = ConsoleContext(screen: screen, editor: editor);
    chat = testChat(
        model: 'provider/test-model',
        now: () => DateTime(2026, 9, 28, 3, 4, 5));
    chat.attachConsole(context);
    control = ModePlugin();
    modeConnection = controlsHost(mode: control).connect();
    modes = ModeView(mode: ConnectionModeObservation(modeConnection))
      ..attachConsole(context);
  });
  tearDown(() {
    chat.detachConsole();
    modes.detachConsole();
    modeConnection.close();
    editor.close(reportLatency: false);
    screen.dispose();
    unawaited(io.input.close());
  });
  String transcript() => screen.chat.snapshotLines().join('\n');

  test('overflow resets and replays the projection without duplicate history',
      () async {
    final runtime = chatRuntimes[chat]!;
    final loop = AgentLoop(provider: ScriptedProvider([]), plugins: []);
    runtime.mountOn(loop);
    for (var i = 0; i < 5000; i++) runtime.watch(const SawText('x'));
    await tick();
    expect(transcript(), contains('Earlier live preview omitted'));
    await loop.runTurn(const Input('new turn', id: 'next'));
    await tick();
    final text = transcript();
    expect('new turn'.allMatches(text), hasLength(1));
    expect('(script exhausted)'.allMatches(text), hasLength(1));
  });
  String visible() {
    final vt = VirtualTerminal(width: 80, height: 24)
      ..feed(io.output.toString());
    return List.generate(24, vt.rowText).join('\n');
  }

  void previousRows(int count) {
    chat.entry(
        MessageAppendedEntry(
            turnId: 'old',
            message: Message(role: Role.assistant, content: [
              TextBlock(List.generate(count, (i) => 'old row $i').join('\n')),
            ])),
        LogEvent.appended);
  }

  void previousBlocks(int count) {
    for (var blockIndex = 0; blockIndex < count; blockIndex++) {
      chat.entry(
          MessageAppendedEntry(
              turnId: 'block-$blockIndex',
              message: Message(role: Role.assistant, content: [
                TextBlock(List.generate(
                        500, (rowIndex) => 'block $blockIndex row $rowIndex')
                    .join('\n')),
              ])),
          LogEvent.appended);
    }
  }

  test('theme changes re-render cached transcript without new content', () {
    final themedIo = Io();
    final themedScreen = Screen.withBackend(
        io: themedIo,
        ansi: AnsiCapable.yes,
        backend: AnsiBackend(io: themedIo, ansi: AnsiCapable.yes),
        layout: ScreenLayout.fromSize(80, 24, split: false));
    final themedEditor = LineEditor(screen: themedScreen);
    final themedChat = testChat(model: 'test');
    addTearDown(() {
      themedChat.detachConsole();
      themedEditor.close(reportLatency: false);
      themedScreen.dispose();
      unawaited(themedIo.input.close());
    });
    themedScreen.setTheme(const Theme(chat: ChatTheme(agentText: '31')));
    themedChat.attachConsole(
        ConsoleContext(screen: themedScreen, editor: themedEditor));
    themedChat.entry(
        MessageAppendedEntry(
            turnId: 'old',
            message: Message(
                role: Role.assistant, content: [TextBlock('retained answer')])),
        LogEvent.appended);
    themedChat.repaintConsole();
    expect(themedIo.output.toString(), contains(RegExp(r'\x1b\[[0-9;]*31m')));
    themedIo.output.clear();
    themedScreen.setTheme(const Theme(chat: ChatTheme(agentText: '34')));
    themedChat.repaintConsole();
    final after = themedScreen.chat.snapshotLines().join('\n');
    expect(after, contains('retained answer'));
    expect(themedIo.output.toString(), contains(RegExp(r'\x1b\[[0-9;]*34m')));
    expect(themedIo.output.toString(),
        isNot(contains(RegExp(r'\x1b\[[0-9;]*31m'))));
  });

  test('alerts once at live turn end, never for replay, tools or cancellation',
      () {
    screen.enterAltScreen();
    io.output.clear();
    chat.observe(const ToolStarted(call));
    chat.observe(const ToolFinished(call, ToolResult('done')));
    chat.repaintConsole();
    const complete =
        TurnEndedEntry(turnId: 'done', reason: TurnStopReason.complete);
    chat.entry(complete, LogEvent.replay);
    chat.entry(
        const TurnEndedEntry(
            turnId: 'cancelled', reason: TurnStopReason.cancelled),
        LogEvent.appended);
    expect('\x07'.allMatches(io.output.toString()), isEmpty);
    final before = transcript();
    chat.entry(complete, LogEvent.appended);
    chat.repaintConsole();
    expect('\x07'.allMatches(io.output.toString()), hasLength(1));
    expect(transcript(), before);
    chat.detachConsole();
    chat.entry(complete, LogEvent.appended);
    expect('\x07'.allMatches(io.output.toString()), hasLength(1));
  });

  test('live attention preference also gates requests from other contributions',
      () {
    chat.detachConsole();
    var enabled = true;
    chat = testChat(model: 'test', terminalAlertsEnabled: () => enabled)
      ..attachConsole(context);
    screen.enterAltScreen();
    io.output.clear();
    const complete =
        TurnEndedEntry(turnId: 'done', reason: TurnStopReason.complete);
    chat.entry(complete, LogEvent.appended);
    enabled = false;
    chat.entry(complete, LogEvent.appended);
    context.requestAttention();
    expect('\x07'.allMatches(io.output.toString()), hasLength(1));
    enabled = true;
    context.requestAttention();
    expect('\x07'.allMatches(io.output.toString()), hasLength(2));
    enabled = false;
    chat.detachConsole();
    context.requestAttention();
    expect('\x07'.allMatches(io.output.toString()), hasLength(3),
        reason: 'detach must release its preference binding');
  });

  test(
      'tool-owned descriptions label calls and structured failures read as text',
      () {
    final tools = _Descriptions();
    final loop = AgentLoop(
        provider: ScriptedProvider([]), plugins: [tools, chatRuntimes[chat]!]);
    chatRuntimes[chat]!.mountOn(loop);
    const custom = ToolUse(
        id: 'custom', name: 'third_party', input: {'path': 'notes.txt'});
    chat.observe(const ToolStarted(custom));
    chat.observe(const ToolFinished(
        custom,
        ToolResult(
            '{"code":"conflict","message":"The file changed before this edit.","recovery":"Read it again."}',
            isError: true)));
    expect(transcript(), contains('Review notes · notes.txt'));
    expect(
        chat.blocks.singleWhere((b) => b.kind == ChatBlockKind.toolCall).status,
        contains('The file changed before this edit.'));
    expect(
        chat.blocks
            .singleWhere((b) => b.kind == ChatBlockKind.toolCall)
            .body
            .expand((line) => line.runs)
            .map((run) => run.text)
            .join('\n'),
        contains('Recovery: Read it again.'));
  });

  test('estimated spend shares the strip with update status and trips the cap',
      () async {
    chat.detachConsole();
    var estimated = 15;
    chat = testChat(
        model: 'test',
        tokenCap: 100,
        sessionTokens: () => 60,
        sessionEstimatedTokens: () => estimated);
    chat.attachConsole(context);
    final source = Updates();
    final update = UpdateView(source)..attachConsole(context);
    addTearDown(() {
      update.detachConsole();
      unawaited(source.notifications.close());
    });
    await tick();
    expect(visible(), contains('v0.9.0'));
    expect(visible(), contains('update ⬆ v0.9.1'));
    expect(visible(), contains('Σ 60 +~15 est / 100 · 75%'));
    chat.repaintConsole();
    expect(visible(), contains('update ⬆ v0.9.1'));
    estimated = 40;
    chat.repaintConsole();
    expect(visible(), contains('SPEND LIMIT TRIPPED'));
    expect(visible(), contains('update ⬆ v0.9.1'));
    update.detachConsole();
    expect(visible(), isNot(contains('update ⬆')));
    expect(visible(), contains('SPEND LIMIT TRIPPED'));
    update.attachConsole(context);
    chat.detachConsole();
    expect(visible(), contains('update ⬆ v0.9.1'));
    expect(visible(), isNot(contains('SPEND LIMIT TRIPPED')));
  });
  test(
      'update state changes repaint without a turn and detach removes the subscription',
      () async {
    final source = Updates();
    final update = UpdateView(source)..attachConsole(context);
    addTearDown(() {
      update.detachConsole();
      unawaited(source.notifications.close());
    });
    source.status = const UpdateStatus(UpdatePhase.failed, reason: 'HTTP 429');
    source.notifications.add(null);
    await tick();
    expect(visible(), contains('v0.9.0'));
    expect(visible(), contains('update check failed — HTTP 429'));
    expect(visible(), contains('Σ 0'));
    source.status = const UpdateStatus(UpdatePhase.current);
    source.notifications.add(null);
    await tick();
    expect(visible(), isNot(contains('update check')));
    expect(visible(), contains('v0.9.0'));
    update.detachConsole();
    expect(visible(), isNot(contains('v0.9.0')));
    source.status = const UpdateStatus(UpdatePhase.available, tag: 'v9.0.0');
    source.notifications.add(null);
    await tick();
    expect(visible(), isNot(contains('v9.0.0')));
  });
  test(
      'version and update availability fit beside comma-formatted spend at 80 columns',
      () async {
    chat.detachConsole();
    chat = testChat(
        model: 'test',
        sessionTokens: () => 58,
        sessionEstimatedTokens: () => 8525);
    chat.attachConsole(context);
    await control.commands.single.handler('allow-edits');
    await tick();
    modes.repaintConsole();
    final source = Updates(currentVersion: '0.9.19')
      ..status = const UpdateStatus(UpdatePhase.available, tag: 'v999.0.0');
    final update = UpdateView(source)..attachConsole(context);
    addTearDown(() {
      update.detachConsole();
      unawaited(source.notifications.close());
    });
    final rendered = visible();
    expect(rendered, contains('v0.9.19 · update ⬆ v999.0.0'));
    expect(rendered, contains('Σ 58 +~8,525 est'));
    expect(rendered, contains('mode: approve'));
  });
  test(
      'backend, panels and update fit at 80 columns; wide bars retain the hint',
      () {
    context.bindStatus(
        () => [
              const RenderLine(runs: [RenderRun('notcurses', null)])
            ],
        priority: -20);
    context.bindStatus(
        () => [
              const RenderLine(runs: [RenderRun('1 panel', null)])
            ],
        priority: -10);
    final source = Updates(currentVersion: '0.9.29')
      ..status = const UpdateStatus(UpdatePhase.available, tag: 'v999.0.0');
    final update = UpdateView(source)..attachConsole(context);
    addTearDown(() {
      update.detachConsole();
      unawaited(source.notifications.close());
    });
    final narrow = visible().split('\n').last;
    for (final label in [
      'mode: approve',
      'notcurses',
      '1 panel',
      'v0.9.29',
      'update ⬆ v999.0.0',
      'Σ 0'
    ]) {
      expect(narrow, contains(label));
    }
    io.output.clear();
    screen.resize(ScreenLayout.fromSize(120, 24, split: false));
    update.repaintConsole();
    final wide = VirtualTerminal(width: 120, height: 24)
      ..feed(io.output.toString());
    expect(wide.rowText(23), contains('update ⬆ v999.0.0 · /update'));
  });
  test(
      'Shift-Tab cycles the command authority without submitting or losing a draft',
      () async {
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft\x1b[Z');
    await tick();
    expect(control.mode, PermissionMode.auto);
    expect(transcript(), isNot(contains('mode:')));
    expect(io.output.toString(), contains('mode: auto'));
    await control.commands.single.handler('ask');
    modes.repaintConsole();
    io.feed('\x1b[Z');
    await tick();
    expect(control.mode, PermissionMode.auto);
    io.feed(' intact\r');
    expect(await line, 'draft intact');
    modes.detachConsole();
    final next = editor.readLine('unused');
    await tick();
    io.feed('\x1b[Z\r');
    expect(await next, '');
    expect(control.mode, PermissionMode.auto);
  });
  test('Shift-Tab works during a turn but yields to approval key ownership',
      () async {
    editor.beginCancelMonitor(() {}, onQueueSubmit: (_) {});
    io.feed('queued\x1b[Z');
    await tick();
    expect(control.mode, PermissionMode.auto);
    final read = editor.readKey(globalKeys: true);
    await tick();
    io.feed('\x1b[Z');
    expect(await read, ControlKey(ControlCode.backtab));
    expect(control.mode, PermissionMode.auto);
    editor.endInputCaptureWindow();
    final line = editor.readLine('unused');
    await tick();
    io.feed('\r');
    expect(await line, 'queued');
  });
  test(
      'timestamped Markdown, folded reasoning/tools and model prompt match legacy look',
      () {
    chat.entry(const InputRecordedEntry(turnId: 't', text: 'hello'),
        LogEvent.appended);
    chat.watch(const SawThinking('consider this', startsBlock: true));
    chat.watch(const SawText('## Answer\n\n**bold** and `code`'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 't',
            message: Message(
                role: Role.assistant,
                content: [TextBlock('## Answer\n\n**bold** and `code`')],
                reasoning: [ReasoningBlock('consider this')])),
        LogEvent.appended);
    chat.observe(const ToolStarted(call));
    chat.observe(const ToolOutput(call, 'hello\n'));
    chat.observe(const ToolFinished(
        call, ToolResult('hello\n', elapsed: Duration(milliseconds: 41))));
    expect(transcript(), contains('03:04  hello'));
    expect(transcript(), contains('▸ reasoning  ~4 tokens · 13 chars'));
    expect(transcript(), contains('→ bash · echo hello  ok · 41ms'));
    expect(transcript(), contains('Answer'));
    expect(transcript(), isNot(contains('**bold**')));
    expect(chat.blocks.where((b) => b.kind == ChatBlockKind.reasoning),
        hasLength(1));
    expect(editor.promptBuilder!(), contains('test-model > '));
    expect(transcript(), isNot(contains('tina:')));
    screen.resize(ScreenLayout.fromSize(25, 8, split: false));
    chat.repaintConsole();
    expect(
        chat.renderer
            .render(chat.blocks.first,
                RenderContext(width: 40, theme: screen.theme))
            .first
            .runs
            .first
            .text,
        '03:04 ');
  });

  test('shell prompt follows typing, paste and history without changing input',
      () async {
    final line = editor.readLine('unused');
    await tick();
    io.feed('!');
    await tick();
    expect(visible(), contains('test-model ! '));
    expect(screen.input.buffer, isEmpty);
    expect(screen.input.cursor, 0);
    expect(editor.editState.buffer, '!');
    io.feed('\x7f');
    await tick();
    expect(visible(), contains('test-model > '));
    io.feed('\x1b[200~!echo hello\x1b[201~');
    await tick();
    expect(visible(), contains('test-model ! echo hello'));
    expect(screen.input.buffer, 'echo hello');
    expect(screen.input.cursor, 'echo hello'.length);
    io.feed('\r');
    expect(await line, '!echo hello');
    final next = editor.readLine('unused');
    await tick();
    expect(visible(), contains('test-model > '));
    io.feed('\x1b[A');
    await tick();
    expect(visible(), contains('test-model ! echo hello'));
    expect(screen.input.buffer, 'echo hello');
    io.feed('\r');
    expect(await next, '!echo hello');
  });

  test('shell prefix display tracks cursor edits and restores plain input',
      () async {
    final line = editor.readLine('unused');
    await tick();
    editor.loadEditState('  !echo hi!', 11);
    expect(screen.input.buffer, 'echo hi!');
    expect(screen.input.cursor, 8);
    io.feed('\x1b[DX');
    await tick();
    expect(screen.input.buffer, 'echo hiX!');
    expect(screen.input.cursor, 8);
    expect(editor.editState.buffer, '  !echo hiX!');

    editor.loadEditState('!echo hi!', 1);
    expect(screen.input.cursor, 0);
    io.feed('\x7f');
    await tick();
    expect(screen.input.prompt, contains('test-model > '));
    expect(screen.input.buffer, 'echo hi!');
    expect(screen.input.cursor, 0);
    io.feed('\r');
    expect(await line, 'echo hi!');
  });

  test('shell display preserves long paste chips and original submission',
      () async {
    final command = 'echo ${'x' * 140}';
    final line = editor.readLine('unused');
    await tick();
    io.feed('\x1b[200~!$command\x1b[201~');
    await tick();
    expect(screen.input.prompt, contains('test-model ! '));
    expect(screen.input.buffer, '[Pasted text : ${command.length} chars]');
    expect(screen.input.cursor, screen.input.buffer.length);
    io.feed('\r');
    expect(await line, '!$command');
  });

  test('detaching the chat view releases shell prefix presentation', () {
    editor.loadEditState('!echo hello', 11);
    expect(screen.input.buffer, 'echo hello');
    chat.detachConsole();
    editor.loadEditState('!echo hello', 11);
    expect(screen.input.buffer, '!echo hello');
    expect(editor.hiddenInputPrefixLength, isNull);
  });

  test('shell prompt uses the queued draft during a turn', () async {
    final submitted = <String>[];
    editor.beginCancelMonitor(() {}, onQueueSubmit: submitted.add);
    io.feed('!');
    await tick();
    expect(visible(), contains('test-model ! '));
    expect(screen.input.buffer, isEmpty);
    expect(screen.input.cursor, 0);
    io.feed('\x7f');
    await tick();
    expect(visible(), contains('test-model > '));
    io.feed('!echo queued');
    await tick();
    expect(visible(), contains('test-model ! echo queued'));
    expect(screen.input.buffer, 'echo queued');
    expect(screen.input.cursor, 'echo queued'.length);
    io.feed('\r');
    await tick();
    expect(submitted, ['!echo queued']);
    expect(visible(), contains('[1 queued]'));
    io.feed('next draft');
    await tick();
    expect(visible(), contains('test-model > '));
    editor.endCancelMonitor();
  });

  test('reasoning appears immediately and grows in place while expanded',
      () async {
    chat.entry(const TurnStartedEntry(turnId: 'stream'), LogEvent.appended);
    chat.watch(const SawThinking('first thought', startsBlock: true));
    final block = chat.blocks.single;
    expect(block.subject, 'reasoning (ongoing)');
    expect(transcript(), contains('~4 tokens · 13 chars'));
    block.folded = false;
    chat.repaintConsole();
    chat.watch(const SawThinking(' and more'));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(chat.blocks.single, same(block));
    expect(block.folded, false);
    expect(transcript(), contains('first thought and more'));
    expect(transcript(), contains('~6 tokens · 22 chars'));
    chat.watch(const SawThinkingEnd(complete: true));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'stream',
            message: Message(
                role: Role.assistant,
                content: [TextBlock('answer')],
                reasoning: [ReasoningBlock('first thought and more')])),
        LogEvent.appended);
    chat.entry(
        const TurnEndedEntry(turnId: 'stream', reason: TurnStopReason.complete),
        LogEvent.appended);
    expect(
        chat.blocks.where((b) => b.kind == ChatBlockKind.reasoning), [block]);
    expect(block.subject, 'reasoning');
    expect(block.folded, false);
    expect(transcript(), isNot(contains('ongoing')));
    expect('first thought and more'.allMatches(transcript()), hasLength(1));
    io.output.clear();
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(io.output.toString(), isEmpty,
        reason: 'completed reasoning must not keep repainting');
  });

  test('reasoning retries and cancellation finalize each visible block once',
      () {
    chat.watch(const SawThinking('interrupted', startsBlock: true));
    final first = chat.blocks.single;
    chat.watch(const SawThinkingEnd(complete: false));
    expect(first.subject, 'reasoning (partial)');
    chat.watch(const SawThinking('retry', startsBlock: true));
    final retry = chat.blocks.last;
    expect(retry.subject, 'reasoning (ongoing)');
    chat.entry(
        const TurnEndedEntry(
            turnId: 'stream', reason: TurnStopReason.cancelled),
        LogEvent.appended);
    expect(chat.blocks, [first, retry]);
    expect(retry.subject, 'reasoning (partial)');
    chat.entry(const ContextClearedEntry(), LogEvent.appended);
    expect(chat.blocks, isEmpty);
    chat.watch(const SawThinking('new thought', startsBlock: true));
    chat.watch(const SawThinkingEnd(complete: true));
    expect(chat.blocks.single.subject, 'reasoning');
    expect(transcript(), isNot(contains('interrupted')));
  });
  test(
      'Ctrl-B expands actual output in place, preserves draft, and yields to approval',
      () async {
    chat.observe(const ToolStarted(call));
    chat.observe(const ToolFinished(call, ToolResult('retained output')));
    expect(transcript(), isNot(contains('retained output')));
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft\x02');
    await tick();
    io.feed('\r');
    await tick();
    expect(transcript(), contains('retained output'));
    final approval = editor.readKey(globalKeys: true);
    await tick();
    io.feed('\r');
    expect(await approval, ControlKey(ControlCode.enter));
    expect(
        chat.blocks
            .where((b) => b.kind == ChatBlockKind.toolCall)
            .single
            .folded,
        false);
    io.feed('\x1b');
    await tick();
    io.feed(' intact\r');
    expect(await line, 'draft intact');
  });
  test(
      'replay renders original timestamps, calls, errors and reasoning without executing',
      () {
    chat.detachConsole();
    final loop =
        AgentLoop(provider: ScriptedProvider([]), plugins: [], seedLog: [
      const MessageAppendedEntry(
          turnId: 'old',
          at: '2026-09-28T03:04:05',
          message:
              Message(role: Role.user, content: [TextBlock('old prompt')])),
      MessageAppendedEntry(
          turnId: 'old',
          message: Message(
              role: Role.assistant,
              content: [call.toBlock()],
              reasoning: [ReasoningBlock('old thought')])),
      const MessageAppendedEntry(
          turnId: 'old',
          message: Message(role: Role.user, content: [
            ToolResultBlock(
                toolUseId: 'a', content: 'Permission denied', isError: true)
          ])),
    ]);
    chatRuntimes[chat]!.mountOn(loop);
    chat.attachConsole(context);
    expect(transcript(), contains('03:04  old prompt'));
    expect(transcript(), contains('failed · Permission denied'));
    expect(transcript(), contains('▸ reasoning'));
    expect(chat.blocks.where((b) => b.kind == ChatBlockKind.toolCall),
        hasLength(1));
  });
  test('completion corrects draft, results deduplicate, repeated call ids work',
      () {
    chat.watch(const SawText('draft answer'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 't',
            message: Message(
                role: Role.assistant, content: [TextBlock('correct answer')])),
        LogEvent.appended);
    expect(transcript(), isNot(contains('draft answer')));
    expect('correct answer'.allMatches(transcript()), hasLength(1));
    for (var i = 0; i < 2; i++) {
      chat.entry(
          MessageAppendedEntry(
              turnId: '$i',
              message:
                  Message(role: Role.assistant, content: [call.toBlock()])),
          LogEvent.appended);
      chat.observe(const ToolStarted(call));
      chat.observe(const ToolFinished(call, ToolResult('hello')));
      chat.entry(
          MessageAppendedEntry(
              turnId: '$i',
              message: const Message(role: Role.user, content: [
                ToolResultBlock(toolUseId: 'a', content: 'hello')
              ])),
          LogEvent.appended);
    }
    expect(chat.blocks.where((b) => b.kind == ChatBlockKind.toolCall),
        hasLength(2));
  });
  test('a large single block retains its tail without overrunning pruning', () {
    previousRows(3000);
    expect(chat.blocks, hasLength(1));
    expect(transcript().contains('old row 2999'), isTrue);
    chat.watch(
        SawText(List.generate(3000, (index) => 'new row $index').join('\n')));
    chat.entry(
        const TurnEndedEntry(turnId: 'stream', reason: TurnStopReason.complete),
        LogEvent.appended);
    expect(transcript().contains('new row 2999'), isTrue);
  });

  test('tool and streaming updates preserve recent rows after block pruning',
      () {
    previousBlocks(6);
    expect(chat.blocks, hasLength(5));
    chat.observe(const ToolStarted(call));
    expect(transcript().contains('block 5 row 499'), isTrue);
    chat.observe(const ToolFinished(call, ToolResult('done')));
    expect(transcript().contains('block 5 row 499'), isTrue);
    chat.watch(const SawText('latest answer'));
    chat.watch(const SawText(' continues'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'latest',
            message: Message(
                role: Role.assistant,
                content: [TextBlock('latest answer continues')])),
        LogEvent.appended);
    expect(transcript().contains('block 5 row 499'), isTrue);
    expect('latest answer'.allMatches(transcript()), hasLength(1));
    screen.resize(ScreenLayout.fromSize(60, 15, split: false));
    chat.repaintConsole();
    expect(transcript().contains('block 5 row 499'), isTrue);
  });

  test('pruning severs renderer adjacency to discarded blocks', () {
    previousBlocks(6);
    expect(chat.blocks, hasLength(5));
    final rendered = chat.renderer.render(chat.blocks.first,
        const RenderContext(width: 80, theme: Theme.defaults()));
    expect(rendered.first.runs.first.text, '03:04 ');
  });

  test('pruning preserves the selected tool and rebases fold navigation',
      () async {
    previousBlocks(5);
    chat.observe(const ToolStarted(call));
    chat.observe(const ToolFinished(call, ToolResult('selected tool output')));
    final selected = chat.blocks.last;
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft\x02');
    await tick();
    previousRows(2000);
    expect(chat.blocks.length, lessThan(6));
    expect(chat.blocks, contains(selected));
    chat.writeNotice('still running');
    io.feed('\r');
    await tick();
    expect(selected.folded, isFalse);
    expect(transcript().contains('selected tool output'), isTrue);
    io.feed('\x1b');
    await tick();
    io.feed(' intact\r');
    expect(await line, 'draft intact');
  });

  test('open tool calls remain finishable after older blocks are pruned', () {
    previousBlocks(4);
    chat.observe(const ToolStarted(call));
    final pending = chat.blocks.last;
    previousBlocks(6);
    expect(chat.blocks.first, same(pending));
    chat.observe(
        const ToolFinished(call, ToolResult('finished after pruning')));
    expect(pending.status, 'ok');
    expect(
        pending.body.expand((line) => line.runs).map((run) => run.text).join(),
        contains('finished after pruning'));
  });

  test('authoritative correction to the pending paragraph stays visible', () {
    chat.watch(const SawText('draft paragraph\n\nfinal paragraph'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'corrected',
            message: Message(
                role: Role.assistant, content: [TextBlock('final paragraph')])),
        LogEvent.appended);
    expect(transcript(), contains('final paragraph'));
    expect(transcript(), isNot(contains('draft paragraph')));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'next',
            message: Message(
                role: Role.assistant, content: [TextBlock('next answer')])),
        LogEvent.appended);
    expect(transcript(), contains('final paragraph'));
    expect(transcript(), contains('next answer'));
  });

  test('streaming rewrites its own row after older scrollback is trimmed', () {
    previousRows(2100);
    const sentence = 'This sentence should appear once.';
    const streamed = '$sentence\nSecond preview line.\nThird preview line.';
    const text = '$streamed More detail.';
    chat.watch(const SawText(streamed));
    chat.watch(const SawText(' More detail.'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'new',
            message: Message(role: Role.assistant, content: [TextBlock(text)])),
        LogEvent.appended);
    expect(sentence.allMatches(transcript()), hasLength(1));
    expect(sentence.allMatches(visible()), hasLength(1));
    chat.entry(const ContextClearedEntry(), LogEvent.appended);
    chat.watch(const SawText('fresh paragraph'));
    chat.watch(const SawText(' after clear'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'fresh',
            message: Message(
                role: Role.assistant,
                content: [TextBlock('fresh paragraph after clear')])),
        LogEvent.appended);
    expect(transcript(), contains('fresh paragraph after clear'));
    expect('fresh paragraph'.allMatches(transcript()), hasLength(1));
    expect(transcript(), isNot(contains(sentence)));
  });
  test('a growing paragraph crosses the scrollback limit and survives resize',
      () {
    previousRows(1000);
    const sentence = 'The beginning of this paragraph appears once.';
    final streamed = [
      sentence,
      ...List.generate(1200, (i) => 'preview row $i'),
    ].join('\n');
    chat.watch(SawText(streamed));
    chat.watch(const SawText(' and more'));
    chat.entry(
        MessageAppendedEntry(
            turnId: 'new',
            message: Message(
                role: Role.assistant,
                content: [TextBlock('$streamed and more')])),
        LogEvent.appended);
    expect(sentence.allMatches(transcript()), hasLength(1));
    screen.resize(ScreenLayout.fromSize(60, 15, split: false));
    chat.repaintConsole();
    chat.watch(const SawText('After resizing, this sentence appears once.\n'
        'Second line.\nThird line.'));
    chat.watch(const SawText(' Fourth line.'));
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'resized',
            message: Message(role: Role.assistant, content: [
              TextBlock('After resizing, this sentence appears once.\n'
                  'Second line.\nThird line. Fourth line.'),
            ])),
        LogEvent.appended);
    expect('After resizing'.allMatches(transcript()), hasLength(1));
    expect(sentence.allMatches(transcript()), hasLength(1));
  });
  test('an ongoing status notice updates its line instead of stacking',
        () {
      // The transport backoff ladder reports progress with the same
      // leading segment; the transcript shows ONE live line.
      chat.writeNotice('still no network — attempt 2/16 next in ~1s');
      chat.writeNotice('still no network — attempt 3/16 next in ~2s');
      chat.writeNotice('still no network — attempt 4/16 next in ~4s');
      final notices = chat.blocks
          .where((b) => b.kind == ChatBlockKind.notice)
          .map((b) => b.subject)
          .toList();
      expect(notices, ['still no network — attempt 4/16 next in ~4s']);

      // A different status (no shared leading segment) is its own
      // line; so is a one-off notice without an em dash.
      chat.writeNotice('Pool member a failed; trying the next member.');
      chat.writeNotice('one-off');
      final after = chat.blocks
          .where((b) => b.kind == ChatBlockKind.notice)
          .map((b) => b.subject)
          .toList();
      expect(after, [
        'still no network — attempt 4/16 next in ~4s',
        'Pool member a failed; trying the next member.',
        'one-off',
      ]);
    });

    test('fold navigation finds retained blocks after scrollback is trimmed',
      () async {
    previousRows(2100);
    chat.observe(const ToolStarted(call));
    chat.observe(const ToolFinished(call, ToolResult('retained output\n')));
    for (var i = 0; i < 30; i++) chat.writeNotice('later notice $i');
    final line = editor.readLine('unused');
    await tick();
    expect(visible(), isNot(contains('echo hello')));
    io.feed('draft\x02');
    await tick();
    expect(visible(), contains('echo hello'));
    io.feed('\r');
    await tick();
    expect(visible(), contains('retained output'));
    io.feed('\x1b');
    await tick();
    io.feed(' intact\r');
    expect(await line, 'draft intact');
  });
  test(
      'page keys and wheel reach resumed scrollback without changing the draft',
      () async {
    for (var i = 0; i < 40; i++) {
      chat.writeNotice('history row $i');
    }
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft');
    await tick();
    expect(screen.chat.isTailPinned, true);
    io.output.clear();
    io.feed('\x1b[5~' * 40);
    await tick();
    expect(screen.chat.isTailPinned, false);
    expect(io.output.toString(), contains('history row 0'));
    io.feed('\x1b[6~' * 40);
    await tick();
    expect(screen.chat.isTailPinned, true);
    expect(io.output.toString(), contains('history row 39'));
    io.feed(' intact\r');
    expect(await line, 'draft intact');
  });

  test(
      'Option/Alt scrolls one displayed row and leaves draft, cursor and history intact',
      () async {
    for (var i = 0; i < 40; i++) {
      chat.watch(SawText('history row $i ${'wrapped text ' * 12}\n\n'));
    }
    final line = editor.readLine('unused');
    await tick();
    editor.restoreHistory(['previous input']);
    io.feed('draft\x1b[D\x1b[D');
    await tick();
    final draft = editor.editState;
    List<String> rows() => visible()
        .split('\n')
        .skip(screen.chat.bounds.row)
        .take(screen.chat.usableHeight)
        .toList();
    var previousRows = rows();
    for (final sequence in [
      '\x1b[1;3A',
      '\x1b[1;9A',
      '\x1b\x1b[A',
      '\x1b[<64;10;5M'
    ]) {
      final offset = screen.chat.debugScrollOffset;
      io.feed(sequence);
      await tick();
      expect(screen.chat.debugScrollOffset, offset + 1);
      expect(editor.editState, draft);
      expect(rows().skip(1), previousRows.take(previousRows.length - 1));
      previousRows = rows();
    }
    for (final sequence in [
      '\x1b[1;3B',
      '\x1b[1;9B',
      '\x1b\x1b[B',
      '\x1b[<65;10;5M'
    ]) {
      final offset = screen.chat.debugScrollOffset;
      io.feed(sequence);
      await tick();
      expect(screen.chat.debugScrollOffset, offset - 1);
      expect(editor.editState, draft);
    }
    io.feed('\x1b[A');
    await tick();
    expect(editor.editState.buffer, 'previous input');
    expect(screen.chat.debugScrollOffset, 0);
    io.feed('\x1b[B\r');
    expect(await line, 'draft');
  });

  test('new input returns to the live tail after browsing older messages',
      () async {
    for (var i = 0; i < 70; i++) chat.writeNotice('older message $i');
    screen.chat.scrollBy(-40);
    expect(screen.chat.isTailPinned, false);
    chat.watch(const SawText('response received while browsing\n\n'));
    expect(screen.chat.newWhileScrolled, greaterThan(0));
    chat.entry(
        const InputRecordedEntry(turnId: 'new-input', text: 'new user message'),
        LogEvent.appended);
    await tick();
    expect(screen.chat.isTailPinned, true);
    expect(screen.chat.newWhileScrolled, 0);
    expect(visible(), contains('new user message'));
    chat.watch(const SawText('new visible response\n\n'));
    await tick();
    expect(visible(), contains('new visible response'));
  });

  test('new input dismisses a mouse snapshot that lost its release', () async {
    for (var i = 0; i < 70; i++) chat.writeNotice('older message $i');
    screen.chat.scrollBy(-40);
    final line = editor.readLine('unused');
    await tick();
    final x = screen.chat.bounds.col + 2;
    final y = screen.chat.bounds.row + 3;
    io.feed('\x1b[<0;$x;${y}M');
    await tick();
    expect(visible(), contains('Release to copy'));
    // A session can submit from another control without a local key cancelling
    // the selection first. The old snapshot must not cover the new message.
    chat.entry(
        const InputRecordedEntry(
            turnId: 'new-input', text: 'message after selection'),
        LogEvent.appended);
    await tick();
    expect(visible(), contains('message after selection'));
    expect(visible(), isNot(contains('Release to copy')));
    expect(screen.chat.isTailPinned, true);
    io.feed('\x04');
    expect(await line, isNull);
  });

  test('mouse drag copies across pages without editing the draft', () async {
    final copied = Completer<String>();
    final replacement = ChatView(chat.chat, copyText: (text) async {
      if (!copied.isCompleted) copied.complete(text);
      return true;
    });
    chat.detachConsole();
    replacement.attachConsole(context);
    addTearDown(replacement.detachConsole);
    for (var i = 0; i < 70; i++) {
      replacement.watch(SawText('history row $i\n\n'));
    }
    screen.chat.scrollBy(-50);
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft');
    await tick();
    final draft = editor.editState;
    final x = screen.chat.bounds.col + 1;
    final y = screen.chat.bounds.row + 2;
    final bottom = screen.chat.bounds.row + screen.chat.usableHeight + 1;
    io.feed('\x1b[<0;$x;${y}M');
    io.feed('\x1b[<32;${x + 12};${bottom}M');
    await Future<void>.delayed(const Duration(milliseconds: 250));
    io.feed('\x1b[<0;${x + 12};${bottom}m');
    final text = await copied.future.timeout(const Duration(seconds: 2));
    expect(text, contains('history row'));
    expect(text.split('\n').length, greaterThan(screen.chat.usableHeight));
    expect(editor.editState, draft);
    io.feed('\r');
    expect(await line, 'draft');
  });

  test(
      'line scrolling holds the viewport through streamed output and resumes at the tail',
      () async {
    for (var i = 0; i < 40; i++) chat.writeNotice('history row $i');
    final line = editor.readLine('unused');
    await tick();
    io.feed('draft\x1b[1;3A\x1b[1;3A\x1b[1;3A');
    await tick();
    final top = visible().split('\n')[screen.chat.bounds.row];
    chat.watch(const SawText('streamed one\n\nstreamed two\n\n'));
    await tick();
    expect(screen.chat.isTailPinned, false);
    expect(screen.chat.newWhileScrolled, greaterThan(0));
    expect(visible().split('\n')[screen.chat.bounds.row], top);
    expect(editor.editState.buffer, 'draft');
    io.feed('\x1b[1;9B' * (screen.chat.debugScrollOffset + 2));
    await tick();
    expect(screen.chat.isTailPinned, true);
    expect(screen.chat.newWhileScrolled, 0);
    chat.watch(const SawText('streamed latest\n\n'));
    await tick();
    expect(visible(), contains('streamed latest'));
    io.feed('\r');
    expect(await line, 'draft');
  });

  test('completion and modal key reads retain priority over line scrolling',
      () async {
    for (var i = 0; i < 40; i++) chat.writeNotice('history row $i');
    editor.completionProvider = _Completions();
    final line = editor.readLine('unused');
    await tick();
    io.feed('@');
    await tick();
    expect(editor.isCompleting, true);
    io.feed('\x1b[1;9B');
    await tick();
    expect(editor.isCompleting, true);
    expect(screen.chat.debugScrollOffset, 0);
    io.feed('\x1b');
    await tick();
    for (final global in [false, true]) {
      final read = editor.readKey(globalKeys: global, panelNavigation: false);
      await tick();
      io.feed('\x1b[1;9A');
      expect(await read, ArrowKey(ArrowDirection.up, hasAlt: true));
      expect(screen.chat.debugScrollOffset, 0);
      expect(editor.editState.buffer, '@');
    }
    io.feed('\r');
    expect(await line, '@');
  });

  test('exec displays program with legacy executable fallback', () {
    for (final key in ['program', 'executable']) {
      final call = ToolUse(id: key, name: 'exec', input: {
        key: 'git',
        'args': ['status', '--porcelain=v1', '-b'],
      });
      chat.observe(ToolStarted(call));
      chat.observe(ToolFinished(call, const ToolResult('ok')));
    }
    final subjects = chat.blocks
        .where((b) => b.kind == ChatBlockKind.toolCall)
        .map((b) => b.subject)
        .toList();
    expect(subjects, hasLength(2));
    for (final subject in subjects) {
      expect(subject, contains('git [status, --porcelain=v1, -b]'));
      expect(subject, isNot(contains('null')));
    }
  });

  test('tool output is bounded and terminal controls cannot escape into rows',
      () {
    chat.observe(const ToolStarted(call));
    chat.observe(ToolOutput(call, '\x1b[2J${'x' * 70000}'));
    chat.observe(const ToolFinished(call, ToolResult('done')));
    final body =
        chat.blocks.where((b) => b.kind == ChatBlockKind.toolCall).single.body;
    final text = body.expand((line) => line.runs).map((r) => r.text).join();
    expect(text.length, lessThan(66000));
    expect(text, isNot(contains('\x1b')));
    chat.observe(const ToolOutput(call, 'late text'));
    expect(transcript(), isNot(contains('late text')));
  });

  test('multiline shell headers cannot paint letters in the left margin', () {
    const multiline = ToolUse(id: 'heredoc', name: 'bash', input: {
      'command': "git commit -m \"\$(cat <<'EOF'\nMESSAGE\nEOF\n)\""
    });
    chat.observe(const ToolStarted(multiline));
    chat.observe(const ToolFinished(multiline, ToolResult('committed')));
    chat.writeNotice('Committed.');
    chat.repaintConsole();

    // PTYs with ONLCR translate a literal LF into CRLF. Every painted row
    // must be addressed explicitly, or a heredoc body starts at column zero
    // outside the chat surface and survives subsequent transcript redraws.
    final vt = VirtualTerminal(width: 80, height: 24)
      ..feed(io.output.toString().replaceAll('\n', '\r\n'));
    for (var row = screen.chat.bounds.row;
        row <= screen.chat.bounds.bottom;
        row++) {
      expect(vt.charAt(row, 0), ' ', reason: 'left margin at row $row');
    }
    expect(io.output.toString(), isNot(contains('\n')));
    expect(transcript(), contains('MESSAGE'));
    expect(visible(), contains('Committed.'));
  });

  test(
      'replayed multiline user input keeps each row inside the timestamp gutter',
      () {
    chat.entry(
        const MessageAppendedEntry(
            turnId: 'restored',
            message: Message(role: Role.user, content: [
              TextBlock('first line\nSECOND LINE\nTHIRD LINE'),
            ])),
        LogEvent.replay);
    chat.writeNotice('Resumed.');
    chat.repaintConsole();
    expect(io.output.toString(), isNot(contains('\n')));
    for (final row in screen.chat.snapshotLines()) {
      if (row.contains('SECOND LINE') || row.contains('THIRD LINE')) {
        expect(row, startsWith('       '));
      }
    }
  });
  test('replayed shell transcripts restore ! commands and output', () {
    final entry = PluginStateEntry.snapshot(
      pluginId: 'tina/shell',
      stateKey: 'transcript',
      schemaVersion: 1,
      value: {
        'lines': ['!echo survived', 'survived']
      },
      at: '2026-09-28T03:04:05.000Z',
    );
    chat.entry(entry, LogEvent.replay);
    expect(transcript(), contains('!echo survived'));
    expect(transcript(), contains('survived'));
    // A live append is already shown as session notices; it must not duplicate.
    final count = '!echo survived'.allMatches(transcript()).length;
    chat.entry(entry, LogEvent.appended);
    expect('!echo survived'.allMatches(transcript()).length, count);
  });
  test('prompt and timestamp layout fit small widths and both themes', () {
    for (final theme in [const Theme.dark(), const Theme.light()]) {
      for (final width in [1, 2, 10, 12, 20, 80, 120]) {
        final context = RenderContext(width: width, theme: theme);
        final block = ChatBlock.user('hello long line with wide 界 text');
        final lines = chat.renderer.render(block, context);
        expect(lines, isNotEmpty);
        if (width >= 3) {
          for (final line in lines) {
            expect(plainWidth(line.runs.map((r) => r.text).join()),
                lessThanOrEqualTo(width));
          }
        }
      }
    }
  });
}
