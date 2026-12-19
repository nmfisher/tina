import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/tui.dart';
import 'package:tina_console/tina_console.dart';
import 'package:tina/src/acp/acp_client.dart';

/// A fake stdio, matching the render-loop tests' in-memory terminal seam.
final class _FakeIo implements Stdio {
  final _controller = StreamController<List<int>>();
  final written = StringBuffer();
  @override
  int get terminalColumns => 100;
  @override
  int get terminalLines => 30;
  @override
  Stream<List<int>> get stdin => _controller.stream;
  @override
  bool get hasTerminal => false;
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
  void write(String text) => written.write(text);
  @override
  Stream<ProcessSignal> watchSignal(ProcessSignal signal) =>
      const Stream<ProcessSignal>.empty();
  void feed(String line) => _controller.add('$line\r'.codeUnits);
  Future<void> close() => _controller.close();
}

void main() {
  late Directory ws;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina-acp-tui-');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test('TUI renders an external ACP agent reply and /quit exits', () async {
    final script = File('${ws.path}/fake_agent.dart')
      ..writeAsStringSync(r'''
import 'dart:convert';
import 'dart:io';

Future<void> main() async {
  final lines = stdin.transform(utf8.decoder).transform(const LineSplitter());
  await for (final line in lines) {
    if (line.trim().isEmpty) continue;
    final message = jsonDecode(line) as Map;
    final method = message['method'];
    if (method == null) continue;
    final id = message['id'];
    final params = (message['params'] as Map?) ?? const {};
    Map<String, Object?> result = {};
    if (method == 'initialize') {
      result = {
        'protocolVersion': 1,
        'agentInfo': {'name': 'fake-agent', 'version': '1.0'},
        'agentCapabilities': {},
        'authMethods': [],
      };
    } else if (method == 'session/new') {
      result = {'sessionId': 'fake-session'};
    } else if (method == 'session/prompt') {
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': params['sessionId'],
          'update': {
            'sessionUpdate': 'agent_message_chunk',
            'messageId': 'm1',
            'content': {'type': 'text', 'text': 'TUI PONG'},
          },
        },
      }));
      result = {'stopReason': 'end_turn'};
    } else if (method == 'session/close') {
      result = {};
    }
    stdout.writeln(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': result}));
    await stdout.flush();
    if (method == 'session/close') exit(0);
  }
}
''');

    final client = await AcpClientSession.start(
      command: [Platform.resolvedExecutable, script.path],
      cwd: ws.path,
      version: 'test',
    );
    final session = AcpRemoteTuiSession(client);
    final io = _FakeIo();
    final done = runTui(
      session,
      screen: Screen(io: io, layout: ScreenLayout.fromSize(100, 30)),
      consoleContextFor: (screen, editor) => ConsoleContext(
        screen: screen,
        editor: editor,
        readKey: (_) async => null,
      ),
    );
    await Future<void>.delayed(const Duration(milliseconds: 80));
    io.feed('hello external agent');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(client.connection.inputHistory, contains('hello external agent'));
    io.feed('/quit');
    final code = await done.timeout(const Duration(seconds: 5));
    expect(code, 0);
    expect(io.written.toString(), contains('TUI PONG'));
    await io.close();
  });
}
