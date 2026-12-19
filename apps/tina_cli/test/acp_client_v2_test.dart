import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_engine_2/tina_engine_2.dart' show StopReason;
import 'package:tina/src/acp/acp_client_connection.dart';
import 'package:tina/src/acp/acp_jsonrpc.dart';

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
  test(
    'idle for first request must not finish unacknowledged second',
    () async {
      final fake = _FakeAgent();
      addTearDown(fake.close);
      final first = Completer<void>();
      final second = Completer<void>();
      fake.agent.onRequest('session/prompt', (params) async {
        if (!first.isCompleted) {
          first.complete();
          return {'messageId': 'm1'};
        }
        fake.agent.sendNotification('session/update', {
          'sessionId': 's1',
          'update': {
            'sessionUpdate': 'state_update',
            'state': 'idle',
            'stopReason': 'end_turn',
          },
        });
        await second.future;
        throw const AcpError(-32602, 'second rejected');
      });
      final c = AcpClientConnection(
        rpc: fake.clientRpc,
        sessionId: 's1',
        cwd: Directory.systemTemp.path,
        protocolVersion: 2,
      );
      addTearDown(c.close);
      final a = c.submitRequest('a', id: c.requestWindow.id('a'));
      await first.future;
      final b = c.submitRequest('b', id: c.requestWindow.id('b'));
      await a.completed;
      second.complete();
      final state = await b.completed.timeout(const Duration(seconds: 1));
      expect(state.state, SessionRequestState.failed);
    },
  );
  test('shared idle before second ack settles both inserted prompts', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    var calls = 0;
    final first = Completer<void>();
    final second = Completer<void>();
    fake.agent.onRequest('session/prompt', (params) async {
      if (++calls == 1) {
        first.complete();
        return {'messageId': 'm1'};
      }
      fake.agent.sendNotification('session/update', {
        'sessionId': 's1',
        'update': {
          'sessionUpdate': 'user_message',
          'messageId': 'm2',
          'content': [{'type': 'text', 'text': 'b'}],
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': 's1',
        'update': {'sessionUpdate': 'state_update', 'state': 'idle'},
      });
      await second.future;
      return {'messageId': 'm2'};
    });
    final c = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: Directory.systemTemp.path,
      protocolVersion: 2,
    );
    addTearDown(c.close);
    final a = c.submitRequest('a', id: c.requestWindow.id('a'));
    await first.future;
    final b = c.submitRequest('b', id: c.requestWindow.id('b'));
    await a.completed.timeout(const Duration(seconds: 1));
    expect(b.snapshot.terminal, isFalse);
    second.complete();
    final state = await b.completed.timeout(const Duration(seconds: 1));
    expect(state.result?.stopReason, StopReason.complete);
  });

  late Directory ws;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina-acp-client-v2-');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test(
    'v2 prompt acknowledges early and completes on idle state_update',
    () async {
      final fake = _FakeAgent();
      addTearDown(fake.close);
      fake.agent.onRequest('session/prompt', (params) async {
        final sid = params['sessionId'];
        fake.agent.sendNotification('session/update', {
          'sessionId': sid,
          'update': {
            'sessionUpdate': 'user_message',
            'messageId': 'u1',
            'content': [
              {'type': 'text', 'text': 'hello v2'},
            ],
          },
        });
        fake.agent.sendNotification('session/update', {
          'sessionId': sid,
          'update': {'sessionUpdate': 'state_update', 'state': 'running'},
        });
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 20), () {
            fake.agent.sendNotification('session/update', {
              'sessionId': sid,
              'update': {
                'sessionUpdate': 'agent_message_chunk',
                'messageId': 'a1',
                'content': {'type': 'text', 'text': 'v2 answer'},
              },
            });
            fake.agent.sendNotification('session/update', {
              'sessionId': sid,
              'update': {
                'sessionUpdate': 'state_update',
                'state': 'idle',
                'stopReason': 'end_turn',
              },
            });
          }),
        );
        return {'messageId': 'u1'};
      });

      final connection = AcpClientConnection(
        rpc: fake.clientRpc,
        sessionId: 's1',
        cwd: ws.path,
        protocolVersion: 2,
      );
      addTearDown(connection.close);
      final request = connection.submitRequest(
        'hello v2',
        id: connection.requestWindow.id('v2r1'),
      );
      final done = await request.completed.timeout(const Duration(seconds: 2));
      expect(done.state, SessionRequestState.completed);
      expect(done.result?.stopReason, StopReason.complete);
      expect(connection.status.running, isFalse);

      final snapshot = connection.attach();
      final history = connection
          .history(snapshot: snapshot.initial, limit: 128)
          .entries;
      expect(
        history.any(
          (e) => e['type'] == 'input_recorded' && e['text'] == 'hello v2',
        ),
        isTrue,
      );
      final assistant = history
          .where((e) => e['type'] == 'message_appended')
          .map((e) => e['message'] as Map)
          .firstWhere((m) => m['role'] == 'assistant');
      final text = (assistant['content'] as List)
          .map((b) => (b as Map)['text'])
          .join();
      expect(text, 'v2 answer');
      snapshot.close();
    },
  );

  test('v2 whole-message upserts, tool updates, and plan_update', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    fake.agent.onRequest('session/prompt', (params) async {
      final sid = params['sessionId'];
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'plan_update',
          'plan': {
            'type': 'items',
            'planId': 'plan-1',
            'entries': [
              {'content': 'step one', 'priority': 'high', 'status': 'pending'},
            ],
          },
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-v2',
          'title': 'Read file',
          'name': 'read',
          'kind': 'read',
          'status': 'pending',
          'rawInput': {'path': 'a.txt'},
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call_content_chunk',
          'toolCallId': 'call-v2',
          'content': {
            'type': 'content',
            'content': {'type': 'text', 'text': 'file body'},
          },
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'tool_call_update',
          'toolCallId': 'call-v2',
          'status': 'completed',
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'agent_message',
          'messageId': 'a2',
          'content': [
            {'type': 'text', 'text': 'first'},
          ],
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'agent_message',
          'messageId': 'a2',
          'content': [
            {'type': 'text', 'text': 'replaced'},
          ],
        },
      });
      fake.agent.sendNotification('session/update', {
        'sessionId': sid,
        'update': {
          'sessionUpdate': 'state_update',
          'state': 'idle',
          'stopReason': 'end_turn',
        },
      });
      return {'messageId': 'u2'};
    });

    final connection = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: ws.path,
      protocolVersion: 2,
    );
    addTearDown(connection.close);
    final request = connection.submitRequest(
      'do it',
      id: connection.requestWindow.id('v2r2'),
    );
    await request.completed.timeout(const Duration(seconds: 2));
    final snapshot = connection.attach();
    final features = snapshot.initial.features;
    final plans = features['tina/plans'] as Map;
    expect(((plans['items'] as List).single as Map)['text'], 'step one');

    final history = connection
        .history(snapshot: snapshot.initial, limit: 128)
        .entries;
    expect(
      history.any(
        (e) =>
            e['type'] == 'message_appended' &&
            ((e['message'] as Map)['content'] as List).any(
              (b) => (b as Map)['type'] == 'tool_use' && b['id'] == 'call-v2',
            ),
      ),
      isTrue,
    );
    expect(
      history.any(
        (e) =>
            e['type'] == 'message_appended' &&
            ((e['message'] as Map)['content'] as List).any(
              (b) =>
                  (b as Map)['type'] == 'tool_result' &&
                  b['content'] == 'file body',
            ),
      ),
      isTrue,
    );
    final assistant = history
        .where((e) => e['type'] == 'message_appended')
        .map((e) => e['message'] as Map)
        .where((m) => m['role'] == 'assistant' && m['content'] is List)
        .lastWhere(
          (m) =>
              (m['content'] as List).any((b) => (b as Map)['type'] == 'text'),
        );
    expect(((assistant['content'] as List).single as Map)['text'], 'replaced');
    snapshot.close();
  });

  test(r'v2 permission request shape and $/cancel_request outcome', () async {
    final fake = _FakeAgent();
    addTearDown(fake.close);
    Object? agentRpcId;
    final outcomes = <Completer<Object?>>[];
    var calls = 0;
    fake.agent.onRequest('session/prompt', (params) async {
      calls++;
      final sid = params['sessionId'];
      final outcome = Completer<Object?>();
      outcomes.add(outcome);
      final pending = fake.agent.sendRequest('session/request_permission', {
        'sessionId': sid,
        'title': 'Approve write?',
        'description': 'Write a file',
        'subject': {
          'type': 'tool_call',
          'toolCall': {
            'toolCallId': 'call-perm',
            'title': 'Write file',
            'kind': 'edit',
            'status': 'pending',
          },
        },
        'options': [
          {'optionId': 'yes', 'name': 'Yes', 'kind': 'allow_once'},
          {'optionId': 'no', 'name': 'No', 'kind': 'reject_once'},
        ],
      }, (id) => agentRpcId = id);
      if (calls == 1) {
        unawaited(
          pending.then((value) {
            outcome.complete(value);
            fake.agent.sendNotification('session/update', {
              'sessionId': sid,
              'update': {'sessionUpdate': 'state_update', 'state': 'idle'},
            });
          }),
        );
      } else {
        // Cancel the pending permission on the agent side.
        await Future<void>.delayed(const Duration(milliseconds: 80));
        fake.agent.sendNotification(r'$/cancel_request', {
          'requestId': agentRpcId,
        });
        final value = await pending;
        outcome.complete(value);
        fake.agent.sendNotification('session/update', {
          'sessionId': sid,
          'update': {'sessionUpdate': 'state_update', 'state': 'idle'},
        });
      }
      return {'messageId': 'u$calls'};
    });

    final connection = AcpClientConnection(
      rpc: fake.clientRpc,
      sessionId: 's1',
      cwd: ws.path,
      protocolVersion: 2,
    );
    addTearDown(connection.close);
    final first = connection.submitRequest(
      'first',
      id: connection.requestWindow.id('v2r3'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(connection.permissions.pending, hasLength(1));
    final pending = connection.permissions.pending.single;
    expect(pending.title, 'Approve write?');
    expect(pending.description, 'Write a file');
    expect(pending.options.map((o) => o.optionId), ['yes', 'no']);
    expect(connection.permissions.respond(pending.id, 'no'), isTrue);
    await first.completed.timeout(const Duration(seconds: 2));
    expect(await outcomes[0].future, {
      'outcome': {'outcome': 'selected', 'optionId': 'no'},
    });

    calls = 1;
    final second = connection.submitRequest(
      'second',
      id: connection.requestWindow.id('v2r4'),
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(connection.permissions.pending, hasLength(1));
    // The agent sends $/cancel_request; the client answers cancelled.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(connection.permissions.pending, isEmpty);
    final outcome = await outcomes[1].future;
    expect(outcome, {
      'outcome': {'outcome': 'cancelled'},
    });
    await second.completed.timeout(const Duration(seconds: 2));
  });
}
