/// The actionable overflow message reaches both kinds of user: the TUI
/// (a failed turn's detail is written into the transcript) and a headless
/// consumer (the `error` event carries the same diagnostic). The typed
/// failure is what the wires produce for a too-large 400 — here a
/// scripted provider stands in for the wire.
library;

import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/session.dart';
import 'package:tina/src/session_events.dart';
import 'package:tina/tui.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'app_test.dart' show FakeIo, fakeScreen;

const overflow = StreamError(
    "The session's context is full: the next request is 1232371 tokens and "
    "this model's context window is 1048576, so no request can succeed — "
    'continuing cannot work. Start a new session and carry the task over '
    '(a summary or a plan file), or enable compaction (the tina/auto-compact '
    'plugin) so tina summarizes before the ceiling. [HTTP 400: Prompt '
    '1232371 > 1048576 maximum context length]',
    providerCode: 'context_overflow',
    requiresUserAction: true,
    statusCode: 400);

final class _Presentation {
  _Presentation({int width = 400}) {
    io.columns = width;
  }
  final io = FakeIo();
  late final screen = fakeScreen(io);
  late final editor = LineEditor(screen: screen);
  late final context = ConsoleContext(screen: screen, editor: editor);

  String get transcript => screen.chat.snapshotLines().join('\n');

  void dispose() {
    editor.close(reportLatency: false);
    screen.dispose();
    io.closeInput();
  }
}

void main() {
  late Directory root, workspace;
  setUp(() {
    root = Directory.systemTemp.createTempSync('context-overflow-');
    workspace = Directory('${root.path}/workspace')..createSync();
  });
  tearDown(() => root.deleteSync(recursive: true));

  test('the TUI writes the actionable message into the transcript', () async {
    final session = TuiSession.wrap(SessionAssembly.start(
        providerFactory: (_) => ScriptedProvider([
              [overflow]
            ]),
        options: AssemblyOptions(
            configPath: '${root.path}/global',
            workingDirectory: workspace.path,
            plugins: ['tina/chat-tui', 'tina/session-controls'])));
    final screen = _Presentation();
    final view = session.createView();
    addTearDown(() async {
      view.close();
      await session.shutdown();
      screen.dispose();
    });
    view.attachConsole(screen.context);
    unawaited(view.submit('continue'));
    await Future<void>.delayed(const Duration(milliseconds: 300));

    // The notice is a transcript row: wrapped, with the renderer's
    // long-row elision in the middle — the instruction and the raw
    // provider text are both on screen.
    expect(screen.transcript, contains(contextOverflowCode));
    expect(screen.transcript, contains("provider error: The session's context is full"));
    expect(screen.transcript, contains('1232371 tokens'));
    expect(screen.transcript, contains("context window is 1048576"));
    expect(screen.transcript, contains('tina summarizes before the ceiling'));
    expect(screen.transcript, contains('Prompt 1232371 > 1048576 maximum context length'));
  });

  test('the headless error event carries the diagnostic', () async {
    final long = StreamError('${overflow.error} ${'x' * 6000} end-of-provider-text',
        requiresUserAction: true, providerCode: contextOverflowCode);
    final loop = AgentLoop(
        provider: ScriptedProvider([
          [long]
        ]),
        plugins: const []);
    final outcome = await loop.runTurn(const Input('continue', id: 'i1'));
    expect(outcome.stopReason, StopReason.error);
    final projector = SessionEventProjector();
    final events = [
      for (final entry in [for (final e in loop.log) e.toJson()])
        ...projector.project(entry)
    ];
    final error = events.where((e) => e.kind == 'error').single;
    expect(error.data['detail'],
        contains('provider error: The session\'s context is full'));
    expect(error.data['detail'], contains('1048576'));
    expect(error.seq, loop.log.last.seq);
    expect(error.data['provider_code'], contextOverflowCode);
    expect(error.data['detail'], endsWith('end-of-provider-text'));
    expect(outcome.snapshot().providerCode, contextOverflowCode);
    expect(SessionEntry.fromJson(loop.log.last.toJson()), loop.log.last);
  });
}
