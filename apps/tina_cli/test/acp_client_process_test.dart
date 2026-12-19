import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/src/acp/acp_client.dart';

void main() {
  late Directory ws;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina-acp-process-');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test('spawns an ACP agent process and completes a prompt', () async {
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
            'content': {'type': 'text', 'text': 'pong'},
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
    addTearDown(client.shutdown);
    expect(client.connection.sessionId, 'fake-session');
    expect(client.connection.agentName, 'fake-agent');

    final request = client.connection.submitRequest(
      'ping',
      id: client.connection.requestWindow.id('r1'),
    );
    final done = await request.completed;
    expect(done.state.name, 'completed');
    final snapshot = client.connection.attach();
    final history = client.connection
        .history(snapshot: snapshot.initial, limit: 128)
        .entries;
    final assistant = history
        .where((e) => e['type'] == 'message_appended')
        .map((e) => e['message'] as Map)
        .firstWhere((m) => m['role'] == 'assistant');
    final text = (assistant['content'] as List)
        .map((b) => (b as Map)['text'])
        .join();
    expect(text, 'pong');
    snapshot.close();
    await client.shutdown();
  });

  test('negotiates ACP v2 and completes on idle state_update', () async {
    final script = File('${ws.path}/fake_v2_agent.dart')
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
        'protocolVersion': 2,
        'capabilities': {'session': {}},
        'info': {'name': 'fake-v2', 'version': '2.0'},
        'authMethods': [],
      };
    } else if (method == 'session/new') {
      result = {
        'sessionId': 'v2-session',
        'configOptions': [
          {
            'configId': 'mode',
            'name': 'Mode',
            'type': 'select',
            'currentValue': 'approve',
            'options': [
              {'value': 'approve', 'name': 'Approve'},
            ],
          },
        ],
        'availableCommands': [],
      };
    } else if (method == 'session/prompt') {
      final sid = params['sessionId'];
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': sid,
          'update': {
            'sessionUpdate': 'user_message',
            'messageId': 'u1',
            'content': [
              {'type': 'text', 'text': 'ping v2'},
            ],
          },
        },
      }));
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': sid,
          'update': {'sessionUpdate': 'state_update', 'state': 'running'},
        },
      }));
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'result': {'messageId': 'u1'},
      }));
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': sid,
          'update': {
            'sessionUpdate': 'agent_message',
            'messageId': 'a1',
            'content': [
              {'type': 'text', 'text': 'v2 process pong'},
            ],
          },
        },
      }));
      stdout.writeln(jsonEncode({
        'jsonrpc': '2.0',
        'method': 'session/update',
        'params': {
          'sessionId': sid,
          'update': {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'end_turn',
          },
        },
      }));
      await stdout.flush();
      continue;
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
    addTearDown(client.shutdown);
    expect(client.connection.protocolVersion, 2);
    expect(client.connection.sessionId, 'v2-session');
    final request = client.connection.submitRequest(
      'ping v2',
      id: client.connection.requestWindow.id('r2'),
    );
    final done = await request.completed.timeout(const Duration(seconds: 2));
    expect(done.state.name, 'completed');
    final snapshot = client.connection.attach();
    final history = client.connection
        .history(snapshot: snapshot.initial, limit: 128)
        .entries;
    final assistant = history
        .where((e) => e['type'] == 'message_appended')
        .map((e) => e['message'] as Map)
        .firstWhere((m) => m['role'] == 'assistant');
    final text = (assistant['content'] as List)
        .map((b) => (b as Map)['text'])
        .join();
    expect(text, 'v2 process pong');
    snapshot.close();
    await client.shutdown();
  });
}
