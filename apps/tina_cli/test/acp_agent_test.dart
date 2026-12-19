import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';
import 'package:tina/session.dart';
import 'package:tina/src/acp/acp_agent.dart';
import 'package:tina/src/acp/acp_jsonrpc.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

/// Connects two real ACP endpoints over in-memory byte streams.
final class _Pair {
  _Pair._(
    this.client,
    this.serverRpc,
    this.clientToServer,
    this.serverToClient,
    AcpSessionFactory sessionFactory,
  ) {
    server = AcpAgentServer(
      serverRpc,
      options: const AcpAgentOptions(version: 'test'),
      sessionFactory: sessionFactory,
    );
    client.onNotification('session/update', (params) {
      updates.add(Map<String, Object?>.from(params));
    });
  }

  final AcpConnection client;
  final AcpConnection serverRpc;
  late final AcpAgentServer server;
  final StreamController<List<int>> clientToServer;
  final StreamController<List<int>> serverToClient;
  final updates = <Map<String, Object?>>[];

  static _Pair connect({AcpSessionFactory sessionFactory = _sessionFactory}) {
    final c2s = StreamController<List<int>>();
    final s2c = StreamController<List<int>>();
    final serverRpc = AcpConnection(
      input: c2s.stream,
      emit: (line) async {
        s2c.add(utf8.encode('$line\n'));
      },
    );
    final client = AcpConnection(
      input: s2c.stream,
      emit: (line) async {
        c2s.add(utf8.encode('$line\n'));
      },
    );
    return _Pair._(client, serverRpc, c2s, s2c, sessionFactory);
  }

  Future<void> close() async {
    client.close();
    serverRpc.close();
    await server.shutdown();
    await clientToServer.close();
    await serverToClient.close();
  }
}

final class _BlockingProvider extends LlmProvider {
  _BlockingProvider() : super('scripted');
  final started = Completer<void>();
  final _events = StreamController<StreamEvent>();

  @override
  Stream<StreamEvent> send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) {
    if (!started.isCompleted) started.complete();
    _events.onCancel = () {
      if (!_events.isClosed) _events.close();
    };
    return _events.stream;
  }

  @override
  void close() {
    if (!_events.isClosed) _events.close();
  }
}

Future<SessionAssembly> _sessionFactory(
  AcpSessionSpec spec,
  AcpAgentOptions options,
) async {
  return SessionAssembly.start(
    options: AssemblyOptions(
      configPath: '/nonexistent/tina/config',
      workingDirectory: spec.cwd,
      storePath: ':memory:',
      version: options.version,
      interactive: false,
      approvalChannel: 'tina/approvals-stream',
      newSessionId: spec.id,
    ),
    providerFactory: (_) =>
        ScriptedProvider([scriptedReply('hello from tina')]),
  );
}

void main() {
  late Directory ws;
  setUp(() {
    ws = Directory.systemTemp.createTempSync('tina-acp-agent-');
  });
  tearDown(() {
    ws.deleteSync(recursive: true);
  });

  test('initialize, session/new, prompt, streamed reply, close', () async {
    final pair = _Pair.connect();
    addTearDown(pair.close);

    final init = await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
      'clientInfo': {'name': 'test', 'version': '1'},
    });
    expect(init, isA<Map>());
    expect((init as Map)['protocolVersion'], 1);
    expect((init['agentInfo'] as Map)['name'], 'tina');

    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sessionId = (created as Map)['sessionId'] as String;
    expect(sessionId, startsWith('sess_'));
    expect(created['configOptions'], isA<List>());

    final response = await pair.client.sendRequest('session/prompt', {
      'sessionId': sessionId,
      'prompt': [
        {'type': 'text', 'text': 'say hello'},
      ],
    });
    expect(response, {'stopReason': 'end_turn'});
    final texts = [
      for (final n in pair.updates)
        if ((n['update'] as Map)['sessionUpdate'] == 'agent_message_chunk')
          ((n['update'] as Map)['content'] as Map)['text'],
    ];
    expect(texts.join(), contains('hello from tina'));

    final closed = await pair.client.sendRequest('session/close', {
      'sessionId': sessionId,
    });
    expect(closed, isEmpty);
  });

  test('unknown session returns -32002', () async {
    final pair = _Pair.connect();
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    await expectLater(
      pair.client.sendRequest('session/prompt', {
        'sessionId': 'missing',
        'prompt': [
          {'type': 'text', 'text': 'hi'},
        ],
      }),
      throwsA(
        isA<AcpError>().having(
          (e) => e.code,
          'code',
          AcpErrorCode.resourceNotFound,
        ),
      ),
    );
  });

  test('pre-initialize request is rejected as invalid request', () async {
    final pair = _Pair.connect();
    addTearDown(pair.close);
    await expectLater(
      pair.client.sendRequest('session/new', {
        'cwd': ws.path,
        'mcpServers': <Object?>[],
      }),
      throwsA(
        isA<AcpError>().having(
          (e) => e.code,
          'code',
          AcpErrorCode.invalidRequest,
        ),
      ),
    );
  });

  test('protocol version negotiation selects v2 for a newer request', () async {
    final pair = _Pair.connect();
    addTearDown(pair.close);
    final init = await pair.client.sendRequest('initialize', {
      'protocolVersion': 99,
      'capabilities': {},
      'info': {'name': 'test', 'version': '1'},
    });
    expect((init as Map)['protocolVersion'], 2);
    expect((init['capabilities'] as Map)['session'], isA<Map>());
  });

  test('tool calls stream ACP tool updates and a final reply', () async {
    final source = File('${ws.path}/note.txt')..writeAsStringSync('hello file');
    Future<SessionAssembly> factory(
      AcpSessionSpec spec,
      AcpAgentOptions options,
    ) async {
      return SessionAssembly.start(
        options: AssemblyOptions(
          configPath: '/nonexistent/tina/config',
          workingDirectory: ws.path,
          storePath: ':memory:',
          interactive: false,
          approvalChannel: 'tina/approvals-stream',
          newSessionId: spec.id,
        ),
        providerFactory: (_) => ScriptedProvider([
          scriptedReply(
            '',
            calls: [
              ToolUseBlock(
                id: 'call-1',
                name: 'read',
                input: {'filePath': source.path},
              ),
            ],
          ),
          scriptedReply('I read it'),
        ]),
      );
    }

    final pair = _Pair.connect(sessionFactory: factory);
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sid = (created as Map)['sessionId'];
    final response = await pair.client.sendRequest('session/prompt', {
      'sessionId': sid,
      'prompt': [
        {'type': 'text', 'text': 'read the note'},
      ],
    });
    expect(response, {'stopReason': 'end_turn'});
    final updates = [
      for (final n in pair.updates)
        if (n['sessionId'] == sid)
          Map<String, Object?>.from(n['update'] as Map),
    ];
    expect(
      updates.any(
        (u) =>
            u['sessionUpdate'] == 'tool_call' &&
            u['toolCallId'] == 'call-1' &&
            u['name'] == 'read' &&
            u['kind'] == 'read',
      ),
      isTrue,
    );
    expect(
      updates.any(
        (u) =>
            u['sessionUpdate'] == 'tool_call_update' &&
            u['toolCallId'] == 'call-1' &&
            u['status'] == 'completed',
      ),
      isTrue,
    );
    final text = [
      for (final u in updates)
        if (u['sessionUpdate'] == 'agent_message_chunk')
          (u['content'] as Map)['text'],
    ].join();
    expect(text, contains('I read it'));
  });

  test(
    'permission asks reach the client and allow-once executes the tool',
    () async {
      final outside = Directory.systemTemp.createTempSync('tina-acp-outside-');
      addTearDown(() => outside.deleteSync(recursive: true));
      final target = File('${outside.path}/approved.txt');
      Future<SessionAssembly> factory(
        AcpSessionSpec spec,
        AcpAgentOptions options,
      ) async {
        return SessionAssembly.start(
          options: AssemblyOptions(
            configPath: '/nonexistent/tina/config',
            workingDirectory: ws.path,
            storePath: ':memory:',
            interactive: false,
            approvalChannel: 'tina/approvals-stream',
            newSessionId: spec.id,
          ),
          providerFactory: (_) => ScriptedProvider([
            scriptedReply(
              '',
              calls: [
                ToolUseBlock(
                  id: 'write-outside',
                  name: 'write',
                  input: {'filePath': target.path, 'content': 'approved'},
                ),
              ],
            ),
            scriptedReply('written'),
          ]),
        );
      }

      final pair = _Pair.connect(sessionFactory: factory);
      addTearDown(pair.close);
      final permissionRequests = <Map<String, Object?>>[];
      pair.client.onRequest('session/request_permission', (params) async {
        permissionRequests.add(Map<String, Object?>.from(params));
        return {
          'outcome': {'outcome': 'selected', 'optionId': 'allow-once'},
        };
      });
      await pair.client.sendRequest('initialize', {
        'protocolVersion': 1,
        'clientCapabilities': {},
      });
      final created = await pair.client.sendRequest('session/new', {
        'cwd': ws.path,
        'mcpServers': <Object?>[],
      });
      final sid = (created as Map)['sessionId'];
      final response = await pair.client.sendRequest('session/prompt', {
        'sessionId': sid,
        'prompt': [
          {'type': 'text', 'text': 'write outside'},
        ],
      });
      expect(response, {'stopReason': 'end_turn'});
      expect(permissionRequests, hasLength(1));
      final request = permissionRequests.single;
      expect((request['options'] as List).map((o) => (o as Map)['kind']), [
        'allow_once',
        'reject_once',
      ]);
      expect((request['toolCall'] as Map)['toolCallId'], 'write-outside');
      expect(target.existsSync(), isTrue);
      expect(target.readAsStringSync(), 'approved');
    },
  );

  test('session/cancel returns cancelled stop reason', () async {
    late _BlockingProvider provider;
    Future<SessionAssembly> factory(
      AcpSessionSpec spec,
      AcpAgentOptions options,
    ) async {
      provider = _BlockingProvider();
      return SessionAssembly.start(
        options: AssemblyOptions(
          configPath: '/nonexistent/tina/config',
          workingDirectory: ws.path,
          storePath: ':memory:',
          interactive: false,
          approvalChannel: 'tina/approvals-stream',
          newSessionId: spec.id,
        ),
        providerFactory: (_) => provider,
      );
    }

    final pair = _Pair.connect(sessionFactory: factory);
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sid = (created as Map)['sessionId'];
    final pending = pair.client.sendRequest('session/prompt', {
      'sessionId': sid,
      'prompt': [
        {'type': 'text', 'text': 'wait forever'},
      ],
    });
    await provider.started.future.timeout(const Duration(seconds: 2));
    pair.client.sendNotification('session/cancel', {'sessionId': sid});
    final response = await pending.timeout(const Duration(seconds: 2));
    expect(response, {'stopReason': 'cancelled'});
  });

  test('mode config option and legacy set_mode update the session', () async {
    final pair = _Pair.connect();
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sid = (created as Map)['sessionId'];
    final options = created['configOptions'] as List;
    expect(((options.single as Map)['options'] as List), hasLength(2));
    final changed = await pair.client.sendRequest('session/set_config_option', {
      'sessionId': sid,
      'configId': 'mode',
      'value': 'auto',
    });
    expect(
      (((changed as Map)['configOptions'] as List).single
          as Map)['currentValue'],
      'auto',
    );
    await pair.client.sendRequest('session/set_mode', {
      'sessionId': sid,
      'modeId': 'approve',
    });
    final again = await pair.client.sendRequest('session/set_config_option', {
      'sessionId': sid,
      'configId': 'mode',
      'value': 'approve',
    });
    expect(
      (((again as Map)['configOptions'] as List).single as Map)['currentValue'],
      'approve',
    );
  });

  test('session/new is durable before the first prompt', () async {
    final storePath = '${ws.path}/sessions.db';
    final ids = <String>[];
    Future<SessionAssembly> factory(
      AcpSessionSpec spec,
      AcpAgentOptions options,
    ) async {
      ids.add('${spec.id}:${spec.resume}');
      return SessionAssembly.start(
        options: AssemblyOptions(
          configPath: '/nonexistent/tina/config',
          workingDirectory: ws.path,
          storePath: storePath,
          interactive: false,
          approvalChannel: 'tina/approvals-stream',
          newSessionId: spec.resume ? null : spec.id,
          sessionId: spec.resume ? spec.id : null,
        ),
        providerFactory: (_) => ScriptedProvider(const []),
      );
    }

    final pair = _Pair.connect(sessionFactory: factory);
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sid = (created as Map)['sessionId'];
    await pair.client.sendRequest('session/close', {'sessionId': sid});
    final loaded = await pair.client.sendRequest('session/load', {
      'sessionId': sid,
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    expect(loaded, isA<Map>());
    expect(ids.last, '$sid:true');
  });

  test('session/load replays committed user and assistant history', () async {
    final storePath = '${ws.path}/sessions.db';
    final createdIds = <String>[];
    Future<SessionAssembly> factory(
      AcpSessionSpec spec,
      AcpAgentOptions options,
    ) async {
      createdIds.add(spec.id);
      return SessionAssembly.start(
        options: AssemblyOptions(
          configPath: '/nonexistent/tina/config',
          workingDirectory: ws.path,
          storePath: storePath,
          interactive: false,
          approvalChannel: 'tina/approvals-stream',
          newSessionId: spec.resume ? null : spec.id,
          sessionId: spec.resume ? spec.id : null,
        ),
        providerFactory: (_) =>
            ScriptedProvider(spec.resume ? [] : [scriptedReply('first reply')]),
      );
    }

    final pair = _Pair.connect(sessionFactory: factory);
    addTearDown(pair.close);
    await pair.client.sendRequest('initialize', {
      'protocolVersion': 1,
      'clientCapabilities': {},
    });
    final created = await pair.client.sendRequest('session/new', {
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    final sid = (created as Map)['sessionId'];
    await pair.client.sendRequest('session/prompt', {
      'sessionId': sid,
      'prompt': [
        {'type': 'text', 'text': 'first question'},
      ],
    });
    await pair.client.sendRequest('session/close', {'sessionId': sid});

    pair.updates.clear();
    final loaded = await pair.client.sendRequest('session/load', {
      'sessionId': sid,
      'cwd': ws.path,
      'mcpServers': <Object?>[],
    });
    expect(loaded, isA<Map>());
    expect(createdIds.last, sid);
    final replay = [
      for (final n in pair.updates)
        if (n['sessionId'] == sid)
          Map<String, Object?>.from(n['update'] as Map),
    ];
    expect(
      replay.any(
        (u) =>
            u['sessionUpdate'] == 'user_message_chunk' &&
            (u['content'] as Map)['text'] == 'first question',
      ),
      isTrue,
    );
    expect(
      replay.any(
        (u) =>
            u['sessionUpdate'] == 'agent_message_chunk' &&
            (u['content'] as Map)['text'] == 'first reply',
      ),
      isTrue,
    );
  });

  group('ACP v2', () {
    Future<Map<String, Object?>> initializeV2(_Pair pair) async {
      final init = await pair.client.sendRequest('initialize', {
        'protocolVersion': 2,
        'capabilities': <String, Object?>{},
        'info': {'name': 'test', 'version': '1'},
      });
      return Map<String, Object?>.from(init as Map);
    }

    List<Map<String, Object?>> v2Updates(_Pair pair, String sid) => [
      for (final n in pair.updates)
        if (n['sessionId'] == sid)
          Map<String, Object?>.from(n['update'] as Map),
    ];

    test(
      'initialize, session/new, early prompt ack, updates, idempotency',
      () async {
        final pair = _Pair.connect();
        addTearDown(pair.close);
        final init = await initializeV2(pair);
        expect(init['protocolVersion'], 2);
        expect(init['info'], isA<Map>());
        expect((init['capabilities'] as Map)['session'], isA<Map>());
        expect(init.containsKey('agentCapabilities'), isFalse);

        final created = await pair.client.sendRequest('session/new', {
          'cwd': ws.path,
          'mcpServers': <Object?>[],
        });
        final sid = (created as Map)['sessionId'] as String;
        final options = created['configOptions'] as List;
        expect((options.single as Map)['configId'], 'mode');
        expect((options.single as Map).containsKey('id'), isFalse);
        expect(created.containsKey('modes'), isFalse);
        expect(created['availableCommands'], isA<List>());

        final ack = await pair.client
            .sendRequest('session/prompt', {
              'sessionId': sid,
              'idempotencyKey': 'key-1',
              'prompt': [
                {'type': 'text', 'text': 'hello v2'},
              ],
            })
            .timeout(const Duration(seconds: 2));
        final messageId = (ack as Map)['messageId'] as String;
        expect(messageId, isNotEmpty);
        await _waitUntil(
          () => v2Updates(pair, sid).any(
            (u) =>
                u['sessionUpdate'] == 'state_update' &&
                u['state'] == 'idle' &&
                u['stopReason'] == 'end_turn',
          ),
        );
        final updates = v2Updates(pair, sid);
        expect(
          updates.any(
            (u) =>
                u['sessionUpdate'] == 'user_message' &&
                u['messageId'] == messageId,
          ),
          isTrue,
        );
        expect(
          updates.any(
            (u) =>
                u['sessionUpdate'] == 'state_update' && u['state'] == 'running',
          ),
          isTrue,
        );
        final text = [
          for (final u in updates)
            if (u['sessionUpdate'] == 'agent_message_chunk' ||
                u['sessionUpdate'] == 'agent_message')
              u['sessionUpdate'] == 'agent_message'
                  ? ((u['content'] as List).first as Map)['text']
                  : (u['content'] as Map)['text'],
        ].join();
        expect(text, contains('hello from tina'));

        final before = updates.length;
        final retry = await pair.client.sendRequest('session/prompt', {
          'sessionId': sid,
          'idempotencyKey': 'key-1',
          'prompt': [
            {'type': 'text', 'text': 'hello v2'},
          ],
        });
        expect((retry as Map)['messageId'], messageId);
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(
          v2Updates(pair, sid)
              .skip(before)
              .where((u) => u['sessionUpdate'] == 'user_message')
              .length,
          0,
        );
      },
    );

    test('v2 tool_call_update and permission request shape', () async {
      final outside = Directory.systemTemp.createTempSync('tina-acp-v2-out-');
      addTearDown(() => outside.deleteSync(recursive: true));
      final target = File('${outside.path}/approved-v2.txt');
      Future<SessionAssembly> factory(
        AcpSessionSpec spec,
        AcpAgentOptions options,
      ) async {
        return SessionAssembly.start(
          options: AssemblyOptions(
            configPath: '/nonexistent/tina/config',
            workingDirectory: ws.path,
            storePath: ':memory:',
            interactive: false,
            approvalChannel: 'tina/approvals-stream',
            newSessionId: spec.id,
          ),
          providerFactory: (_) => ScriptedProvider([
            scriptedReply(
              '',
              calls: [
                ToolUseBlock(
                  id: 'write-v2',
                  name: 'write',
                  input: {'filePath': target.path, 'content': 'v2 approved'},
                ),
              ],
            ),
            scriptedReply('done v2'),
          ]),
        );
      }

      final pair = _Pair.connect(sessionFactory: factory);
      addTearDown(pair.close);
      final permissionRequests = <Map<String, Object?>>[];
      pair.client.onRequest('session/request_permission', (params) async {
        permissionRequests.add(Map<String, Object?>.from(params));
        return {
          'outcome': {'outcome': 'selected', 'optionId': 'allow-once'},
        };
      });
      await initializeV2(pair);
      final created = await pair.client.sendRequest('session/new', {
        'cwd': ws.path,
        'mcpServers': <Object?>[],
      });
      final sid = (created as Map)['sessionId'];
      await pair.client.sendRequest('session/prompt', {
        'sessionId': sid,
        'prompt': [
          {'type': 'text', 'text': 'write v2'},
        ],
      });
      await _waitUntil(
        () => v2Updates(pair, sid).any(
          (u) =>
              u['sessionUpdate'] == 'state_update' &&
              u['state'] == 'idle' &&
              u['stopReason'] == 'end_turn',
        ),
      );
      expect(permissionRequests, hasLength(1));
      final request = permissionRequests.single;
      expect(request['title'], isA<String>());
      final subject = request['subject'] as Map;
      expect(subject['type'], 'tool_call');
      expect((subject['toolCall'] as Map)['toolCallId'], 'write-v2');
      final updates = v2Updates(pair, sid);
      expect(
        updates.any(
          (u) =>
              u['sessionUpdate'] == 'tool_call_update' &&
              u['toolCallId'] == 'write-v2' &&
              u['title'] != null,
        ),
        isTrue,
      );
      expect(
        updates.any(
          (u) =>
              u['sessionUpdate'] == 'state_update' &&
              u['state'] == 'requires_action',
        ),
        isTrue,
      );
      expect(
        updates.any(
          (u) =>
              u['sessionUpdate'] == 'tool_call_update' &&
              u['toolCallId'] == 'write-v2' &&
              u['status'] == 'completed',
        ),
        isTrue,
      );
      expect(target.readAsStringSync(), 'v2 approved');
    });

    test('v2 session/cancel ends the prompt with idle cancelled', () async {
      late _BlockingProvider provider;
      Future<SessionAssembly> factory(
        AcpSessionSpec spec,
        AcpAgentOptions options,
      ) async {
        provider = _BlockingProvider();
        return SessionAssembly.start(
          options: AssemblyOptions(
            configPath: '/nonexistent/tina/config',
            workingDirectory: ws.path,
            storePath: ':memory:',
            interactive: false,
            approvalChannel: 'tina/approvals-stream',
            newSessionId: spec.id,
          ),
          providerFactory: (_) => provider,
        );
      }

      final pair = _Pair.connect(sessionFactory: factory);
      addTearDown(pair.close);
      await initializeV2(pair);
      final created = await pair.client.sendRequest('session/new', {
        'cwd': ws.path,
        'mcpServers': <Object?>[],
      });
      final sid = (created as Map)['sessionId'];
      final ack = await pair.client.sendRequest('session/prompt', {
        'sessionId': sid,
        'prompt': [
          {'type': 'text', 'text': 'wait forever v2'},
        ],
      });
      expect((ack as Map)['messageId'], isA<String>());
      await provider.started.future.timeout(const Duration(seconds: 2));
      pair.client.sendNotification('session/cancel', {'sessionId': sid});
      await _waitUntil(
        () => v2Updates(pair, sid).any(
          (u) =>
              u['sessionUpdate'] == 'state_update' &&
              u['state'] == 'idle' &&
              u['stopReason'] == 'cancelled',
        ),
      );
    });

    test('v2 session/list and session/resume with replay', () async {
      Future<SessionAssembly> factory(
        AcpSessionSpec spec,
        AcpAgentOptions options,
      ) async {
        return SessionAssembly.start(
          options: AssemblyOptions(
            configPath: '/nonexistent/tina/config',
            workingDirectory: ws.path,
            interactive: false,
            approvalChannel: 'tina/approvals-stream',
            newSessionId: spec.resume ? null : spec.id,
            sessionId: spec.resume ? spec.id : null,
          ),
          providerFactory: (_) => ScriptedProvider(
            spec.resume ? [] : [scriptedReply('saved reply')],
          ),
        );
      }

      final pair = _Pair.connect(sessionFactory: factory);
      addTearDown(pair.close);
      await initializeV2(pair);
      final created = await pair.client.sendRequest('session/new', {
        'cwd': ws.path,
        'mcpServers': <Object?>[],
      });
      final sid = (created as Map)['sessionId'];
      final ack = await pair.client.sendRequest('session/prompt', {
        'sessionId': sid,
        'prompt': [
          {'type': 'text', 'text': 'saved question'},
        ],
      });
      final promptMessageId = (ack as Map)['messageId'] as String;
      await _waitUntil(
        () => v2Updates(pair, sid).any(
          (u) =>
              u['sessionUpdate'] == 'state_update' &&
              u['state'] == 'idle' &&
              u['stopReason'] == 'end_turn',
        ),
      );
      await pair.client.sendRequest('session/close', {'sessionId': sid});

      final listed = await pair.client.sendRequest('session/list', {
        'cwd': ws.path,
      });
      final sessions = (listed as Map)['sessions'] as List;
      expect(sessions.any((s) => (s as Map)['sessionId'] == sid), isTrue);
      expect(
        (sessions.firstWhere((s) => (s as Map)['sessionId'] == sid)
            as Map)['cwd'],
        ws.path,
      );
      final allListed = await pair.client.sendRequest('session/list', {});
      expect(
        ((allListed as Map)['sessions'] as List).any(
          (s) => (s as Map)['sessionId'] == sid,
        ),
        isTrue,
      );

      pair.updates.clear();
      final resumed = await pair.client.sendRequest('session/resume', {
        'sessionId': sid,
        'cwd': ws.path,
        'replayFrom': {'type': 'start'},
      });
      expect((resumed as Map)['configOptions'], isA<List>());
      final updates = v2Updates(pair, sid);
      final replayComplete = updates.indexWhere(
        (u) => u['sessionUpdate'] == 'replay_complete',
      );
      final idle = updates.indexWhere(
        (u) => u['sessionUpdate'] == 'state_update' && u['state'] == 'idle',
      );
      expect(replayComplete, greaterThanOrEqualTo(0));
      expect(idle, greaterThan(replayComplete));
      expect(
        updates.any(
          (u) =>
              u['sessionUpdate'] == 'user_message' &&
              u['messageId'] == promptMessageId &&
              ((u['content'] as List).first as Map)['text'] == 'saved question',
        ),
        isTrue,
      );
      expect(
        updates.any(
          (u) =>
              u['sessionUpdate'] == 'agent_message' &&
              ((u['content'] as List).first as Map)['text'] == 'saved reply',
        ),
        isTrue,
      );

      // v1-only and removed v2 methods are method-not-found on a v2
      // connection.
      await expectLater(
        pair.client.sendRequest('session/load', {
          'sessionId': sid,
          'cwd': ws.path,
          'mcpServers': <Object?>[],
        }),
        throwsA(
          isA<AcpError>().having(
            (e) => e.code,
            'code',
            AcpErrorCode.methodNotFound,
          ),
        ),
      );
      await expectLater(
        pair.client.sendRequest('session/set_mode', {
          'sessionId': sid,
          'modeId': 'auto',
        }),
        throwsA(
          isA<AcpError>().having(
            (e) => e.code,
            'code',
            AcpErrorCode.methodNotFound,
          ),
        ),
      );
    });
  });
}

Future<void> _waitUntil(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 3));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition was not met before timeout');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}
