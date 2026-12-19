import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina/src/acp/acp_client_connection.dart';
import 'package:tina/src/acp/acp_jsonrpc.dart';
import 'package:tina_engine_2/tina_engine_2.dart' show StopReason;

final class _FakeAgent {
  _FakeAgent() {
    agent = AcpConnection(
      input: _c2s.stream,
      emit: (line) async => _s2c.add(utf8.encode('$line\n')),
    );
    clientRpc = AcpConnection(
      input: _s2c.stream,
      emit: (line) async => _c2s.add(utf8.encode('$line\n')),
    );
  }
  final _c2s = StreamController<List<int>>();
  final _s2c = StreamController<List<int>>();
  late final AcpConnection agent;
  late final AcpConnection clientRpc;

  Future<void> close() async {
    agent.close();
    clientRpc.close();
    await _c2s.close();
    await _s2c.close();
  }
}

void main() {
  late Directory ws;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina-acp-client-');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test('prompt streams preview, commits history, and finishes', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    final gate = Completer<void>();
    fake.agent.onRequest('session/prompt', (params) async {
      final sid = params['sessionId'];
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'agent_thought_chunk',
          'messageId': 'm1',
          'content': {'type': 'text', 'text': 'thinking'},
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'm1',
          'content': {'type': 'text', 'text': 'hello'},
        },
      });
      await gate.future;
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'agent_message_chunk',
          'messageId': 'm1',
          'content': {'type': 'text', 'text': ' world'},
        },
      });
      return {'stopReason': 'end_turn'};
    });

    final connection = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: ws.path,
      agentName: 'fake',
    );
    addTearDown(connection.close);
    final request = connection.submitRequest(
      'say hello',
      id: connection.requestWindow.id('r1'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(connection.status.running, isTrue);
    final snapshot = connection.attach();
    final chat = snapshot.initial.features['tina/chat-tui'] as Map;
    final preview = chat['preview'] as List;
    expect(
      preview.map((e) => (e as Map)['text']).join('|'),
      contains('thinking'),
    );
    expect(preview.map((e) => (e as Map)['text']).join('|'), contains('hello'));

    gate.complete();
    final completed = await request.completed;
    expect(completed.state, SessionRequestState.completed);
    expect(completed.result?.stopReason, StopReason.complete);
    expect(connection.status.running, isFalse);
    final history = snapshot.history(snapshot: snapshot.initial, limit: 128);
    final entries = snapshot.history(
      snapshot: await _latestSnapshot(connection),
      limit: 128,
    );
    expect(history, isNotNull);
    final all = entries.entries;
    expect(all.any((e) => e['type'] == 'input_recorded'), isTrue);
    final message = all
        .where((e) => e['type'] == 'message_appended')
        .map((e) => e['message'] as Map)
        .firstWhere((m) => m['role'] == 'assistant');
    final text = (message['content'] as List)
        .where((b) => (b as Map)['type'] == 'text')
        .map((b) => (b as Map)['text'])
        .join();
    expect(text, 'hello world');
    snapshot.close();
  });

  test('tool calls update active tools and commit result entries', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    final gate = Completer<void>();
    fake.agent.onRequest('session/prompt', (params) async {
      final sid = params['sessionId'];
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call1',
          'title': 'Read a file',
          'name': 'read',
          'kind': 'read',
          'status': 'pending',
          'rawInput': {'path': 'a.txt'},
        },
      });
      await gate.future;
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call1',
          'status': 'completed',
          'content': [
            {
              'type': 'content',
              'content': {'type': 'text', 'text': 'file body'},
            },
          ],
        },
      });
      return {'stopReason': 'end_turn'};
    });

    final connection = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: ws.path,
    );
    addTearDown(connection.close);
    final request = connection.submitRequest(
      'read it',
      id: connection.requestWindow.id('r2'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    final live = connection.attach();
    expect(live.initial.activeTools['call1'], isA<Map>());
    final liveHistory = await _latestSnapshot(connection);
    final toolEntries = connection
        .history(snapshot: liveHistory, limit: 128)
        .entries
        .where((e) => e['type'] == 'message_appended')
        .toList();
    expect(
      toolEntries.any(
        (e) =>
            (((e['message'] as Map)['content'] as List).first as Map)['type'] ==
            'tool_use',
      ),
      isTrue,
    );

    gate.complete();
    await request.completed;
    final after = await _latestSnapshot(connection);
    expect(after.activeTools, isEmpty);
    final results = connection
        .history(snapshot: after, limit: 128)
        .entries
        .where(
          (e) =>
              e['type'] == 'message_appended' &&
              (((e['message'] as Map)['role']) == 'user'),
        );
    expect(results, isNotEmpty);
    live.close();
  });

  test('permission request returns the exact selected option', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    Object? agentOutcome;
    fake.agent.onRequest('session/prompt', (params) async {
      final sid = params['sessionId'];
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call',
          'toolCallId': 'call1',
          'title': 'Write file',
          'name': 'write',
          'kind': 'edit',
          'status': 'pending',
        },
      });
      agentOutcome = await fake.agent.sendRequest(
        'session/request_permission',
        {
          'sessionId': sid,
          'toolCall': {'toolCallId': 'call1'},
          'options': [
            {'optionId': 'yes-once', 'name': 'Yes', 'kind': 'allow_once'},
            {'optionId': 'no', 'name': 'No', 'kind': 'reject_once'},
          ],
        },
      );
      return {'stopReason': 'end_turn'};
    });

    final connection = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: ws.path,
    );
    addTearDown(connection.close);
    final request = connection.submitRequest(
      'write it',
      id: connection.requestWindow.id('r3'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(connection.permissions.pending, hasLength(1));
    final pending = connection.permissions.pending.single;
    expect(pending.options.map((o) => o.optionId), ['yes-once', 'no']);
    expect(connection.permissions.respond(pending.id, 'no'), isTrue);
    await request.completed;
    expect(agentOutcome, {
      'outcome': {'outcome': 'selected', 'optionId': 'no'},
    });
  });
}

Future<SessionSnapshot> _latestSnapshot(AcpClientConnection connection) async {
  final attachment = connection.attach();
  final snapshot = attachment.initial;
  attachment.close();
  return snapshot;
}
