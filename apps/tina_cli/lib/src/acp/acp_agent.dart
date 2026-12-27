/// ACP v1 agent mode: Tina as the agent an editor launches over stdio.
///
/// One process hosts a map of ACP sessions. Each session owns one
/// [SessionAssembly]/[Host]; the adapter translates engine observations
/// into ACP `session/update` notifications and answers permission asks
/// through `session/request_permission`.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Directory, File, stderr, stdin, stdout;
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:tina_approvals/tina_approvals.dart';
import 'package:tina_chat/tina_chat.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_mode/tina_mode.dart';
import 'package:tina_persistence/tina_persistence.dart'
    show PersistencePlugin, SessionStore;
import 'package:tina_plans/tina_plans.dart';

import '../../session.dart'
    show
        AssemblyOptions,
        AssemblyWriter,
        SessionAssembly,
        defaultSessionStorePath;
import 'acp_jsonrpc.dart';

/// Options fixed for the lifetime of the ACP agent process.
final class AcpAgentOptions {
  const AcpAgentOptions({
    this.configPath,
    this.storePath,
    this.model,
    this.profile,
    this.osSandbox = true,
    this.version = '0.0.0',
  });
  final String? configPath;
  final String? storePath;
  final String? model;
  final String? profile;
  final bool osSandbox;
  final String version;
}

/// What a session needs from the ACP client's `session/new`/`session/load`.
final class AcpSessionSpec {
  const AcpSessionSpec({
    required this.id,
    required this.cwd,
    this.resume = false,
  });
  final String id;
  final String cwd;
  final bool resume;
}

typedef AcpSessionFactory =
    Future<SessionAssembly> Function(
      AcpSessionSpec spec,
      AcpAgentOptions options,
    );

/// Builds one Tina assembly for an ACP session. The default is the real
/// application assembly; tests inject a scripted provider through this.
Future<SessionAssembly> defaultAcpSessionFactory(
  AcpSessionSpec spec,
  AcpAgentOptions options,
) async {
  return SessionAssembly.start(
    writer: const _StderrAssemblyWriter(),
    options: AssemblyOptions(
      configPath: options.configPath,
      storePath: options.storePath,
      workingDirectory: spec.cwd,
      version: options.version,
      model: options.model,
      profile: options.profile,
      osSandbox: options.osSandbox,
      interactive: false,
      approvalChannel: 'tina/approvals-stream',
      newSessionId: spec.resume ? null : spec.id,
      sessionId: spec.resume ? spec.id : null,
    ),
  );
}

/// Runs the ACP agent over [input]/[emit]. Returns the process exit code.
Future<int> runAcpAgent({
  AcpAgentOptions options = const AcpAgentOptions(),
  AcpSessionFactory? sessionFactory,
  Stream<List<int>>? input,
  Future<void> Function(String line)? emit,
  void Function(String message, [Object? error, StackTrace? stack])? log,
}) async {
  final rpc = AcpConnection(
    input: input ?? stdin,
    emit:
        emit ??
        (line) async {
          stdout.writeln(line);
          await stdout.flush();
        },
    log: log ?? _stderrLog,
  );
  final server = AcpAgentServer(
    rpc,
    options: options,
    sessionFactory: sessionFactory ?? defaultAcpSessionFactory,
  );
  await rpc.done;
  await server.shutdown();
  return 0;
}

/// The ACP protocol front end over one connection.
final class AcpAgentServer {
  AcpAgentServer(
    this._rpc, {
    required this.options,
    required this.sessionFactory,
  }) {
    _register();
  }

  final AcpConnection _rpc;
  final AcpAgentOptions options;
  final AcpSessionFactory sessionFactory;
  final _sessions = <String, _AgentSession>{};
  final _knownCwds = <String>{};
  bool _initialized = false;
  bool _sawNonInitializeRequest = false;
  int _protocolVersion = 1;

  void _register() {
    _rpc.onRequest('initialize', _initialize);
    _rpc.onRequest('session/new', _newSession);
    _rpc.onRequest('session/resume', _resumeSession);
    _rpc.onRequest('session/list', _listSessions);
    _rpc.onRequest('session/load', _loadSession);
    _rpc.onRequest('session/prompt', _prompt);
    _rpc.onRequest('session/set_config_option', _setConfigOption);
    _rpc.onRequest('session/set_mode', _setMode);
    _rpc.onRequest('session/close', _closeSession);
    _rpc.onNotification('session/cancel', _cancel);
  }

  Future<void> shutdown() async {
    await _rpc.flush();
    for (final session in _sessions.values.toList()) {
      await session.dispose();
    }
    _sessions.clear();
  }

  void _requireInitialized({bool markRequest = true}) {
    if (!_initialized) {
      throw const AcpError(
        AcpErrorCode.invalidRequest,
        'Initialize must complete before other requests',
      );
    }
    if (markRequest) _sawNonInitializeRequest = true;
  }

  Future<Object?> _initialize(Map<String, Object?> params) async {
    if (_sawNonInitializeRequest) {
      throw const AcpError(
        AcpErrorCode.invalidRequest,
        'initialize cannot be repeated after another request',
      );
    }
    final requested = params['protocolVersion'];
    if (requested is! int || requested < 0 || requested > 65535) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'protocolVersion must be an integer in 0..65535',
      );
    }
    if (requested < 1) {
      throw AcpError(-32022, 'Unsupported protocol version', {
        'requested': requested,
        'supported': [1, 2],
      });
    }
    final selected = requested >= 2 ? 2 : 1;
    _initialized = true;
    _protocolVersion = selected;
    if (selected == 2) {
      return {
        'protocolVersion': 2,
        'capabilities': {'session': <String, Object?>{}},
        'info': {'name': 'tina', 'title': 'Tina', 'version': options.version},
        'authMethods': <Object?>[],
      };
    }
    return {
      'protocolVersion': 1,
      'agentCapabilities': {
        'loadSession': true,
        'promptCapabilities': {
          'image': false,
          'audio': false,
          'embeddedContext': false,
        },
        'mcpCapabilities': {'http': false, 'sse': false},
        'sessionCapabilities': {'close': <String, Object?>{}},
      },
      'agentInfo': {
        'name': 'tina',
        'title': 'Tina',
        'version': options.version,
      },
      'authMethods': <Object?>[],
    };
  }

  Future<Object?> _newSession(Map<String, Object?> params) async {
    _requireInitialized();
    final cwd = _absoluteDirectory(params['cwd']);
    final mcp = params['mcpServers'];
    if (mcp != null && mcp is! List) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'mcpServers must be an array',
      );
    }
    if (mcp is List && mcp.isNotEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'Client-provided MCP servers are not supported yet',
      );
    }
    final id = _newSessionId();
    final assembly = await sessionFactory(
      AcpSessionSpec(id: id, cwd: cwd),
      options,
    );
    for (final plugin in assembly.host.plugins) {
      if (plugin case final PersistencePlugin persistence) {
        persistence.registerEmptySession();
        break;
      }
    }
    final session = _AgentSession(this, id, assembly, cwd, _protocolVersion);
    _sessions[id] = session;
    _knownCwds.add(cwd);
    return {'sessionId': id, ...session.configResult()};
  }

  Future<Object?> _resumeSession(Map<String, Object?> params) async {
    _requireInitialized();
    if (_protocolVersion != 2) {
      throw const AcpError(
        AcpErrorCode.methodNotFound,
        'session/resume is available on ACP v2 connections',
      );
    }
    final id = _sessionId(params);
    final cwd = _absoluteDirectory(params['cwd']);
    final mcp = params['mcpServers'];
    if (mcp != null && mcp is! List) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'mcpServers must be an array',
      );
    }
    if (mcp is List && mcp.isNotEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'Client-provided MCP servers are not supported yet',
      );
    }
    final rawReplay = params['replayFrom'];
    var replay = false;
    if (rawReplay != null) {
      if (rawReplay is! Map || rawReplay['type'] is! String) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'replayFrom must be an object with a string type',
        );
      }
      if (rawReplay['type'] != 'start') {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'Unsupported replayFrom cursor type',
        );
      }
      replay = true;
    }
    var session = _sessions[id];
    if (session != null) {
      if (session.cwd != cwd) {
        throw AcpError(
          AcpErrorCode.invalidParams,
          'cwd does not match the session workspace',
          {'sessionId': id},
        );
      }
    } else {
      final SessionAssembly assembly;
      try {
        assembly = await sessionFactory(
          AcpSessionSpec(id: id, cwd: cwd, resume: true),
          options,
        );
      } on Object catch (error) {
        throw AcpError(
          AcpErrorCode.resourceNotFound,
          'Session not found: $error',
          {'sessionId': id},
        );
      }
      session = _AgentSession(this, id, assembly, cwd, 2);
      _sessions[id] = session;
    }
    _knownCwds.add(cwd);
    await session.resumeV2(replay: replay);
    return session.configResult();
  }

  Future<Object?> _listSessions(Map<String, Object?> params) async {
    _requireInitialized();
    if (_protocolVersion != 2) {
      throw const AcpError(
        AcpErrorCode.methodNotFound,
        'session/list is available on ACP v2 connections',
      );
    }
    String? cwd;
    final rawCwd = params['cwd'];
    if (rawCwd != null) {
      if (rawCwd is! String || rawCwd.isEmpty || !p.isAbsolute(rawCwd)) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'cwd must be an absolute path',
        );
      }
      cwd = p.normalize(rawCwd);
    }
    var offset = 0;
    final rawCursor = params['cursor'];
    if (rawCursor != null) {
      if (rawCursor is! String) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'cursor must be a string',
        );
      }
      try {
        final decoded = jsonDecode(utf8.decode(base64Url.decode(rawCursor)));
        if (decoded is Map &&
            decoded['offset'] is int &&
            (decoded['offset'] as int) >= 0) {
          offset = decoded['offset'] as int;
        } else {
          throw const FormatException('bad cursor');
        }
      } on Object {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'Invalid session/list cursor',
        );
      }
    }
    final infos = <String, Map<String, Object?>>{};
    final activity = <String, DateTime>{};
    for (final session in _sessions.values) {
      if (cwd != null && session.cwd != cwd) continue;
      infos[session.id] = {'sessionId': session.id, 'cwd': session.cwd};
      activity[session.id] = DateTime.now().toUtc();
    }
    final scopes = <(String, String)>[];
    if (cwd != null) {
      scopes.add((cwd, options.storePath ?? defaultSessionStorePath(cwd)));
    } else {
      for (final known in _knownCwds) {
        scopes.add((
          known,
          options.storePath ?? defaultSessionStorePath(known),
        ));
      }
    }
    for (final (scopeCwd, path) in scopes) {
      if (!File(path).existsSync()) continue;
      SessionStore? store;
      try {
        store = SessionStore.open(path, readOnly: true);
        for (final stored in store.list()) {
          if ((stored.details?.depth ?? 0) != 0) continue;
          infos.putIfAbsent(
            stored.id,
            () => {
              'sessionId': stored.id,
              'cwd': scopeCwd,
              if (stored.title != null && stored.title!.isNotEmpty)
                'title': stored.title,
              if (stored.lastSavedAt != null)
                'updatedAt': stored.lastSavedAt!.toUtc().toIso8601String(),
            },
          );
          if (stored.lastSavedAt != null) {
            activity[stored.id] = stored.lastSavedAt!;
          }
        }
      } catch (_) {
        // A listing failure does not break the connection; return what
        // this server already knows.
      } finally {
        store?.close();
      }
    }
    final ordered = infos.values.toList()
      ..sort((a, b) {
        final left = activity['${a['sessionId']}'];
        final right = activity['${b['sessionId']}'];
        if (left == null && right == null) return 0;
        if (left == null) return 1;
        if (right == null) return -1;
        return right.compareTo(left);
      });
    const pageSize = 50;
    final start = offset.clamp(0, ordered.length);
    final end = (start + pageSize).clamp(start, ordered.length);
    final page = ordered.sublist(start, end);
    return {
      'sessions': page,
      if (end < ordered.length)
        'nextCursor': base64Url.encode(
          utf8.encode(jsonEncode({'offset': end})),
        ),
    };
  }

  Future<Object?> _loadSession(Map<String, Object?> params) async {
    _requireInitialized();
    if (_protocolVersion != 1) {
      throw const AcpError(
        AcpErrorCode.methodNotFound,
        'session/load was removed in ACP v2; use session/resume',
      );
    }
    final id = _sessionId(params);
    if (_sessions.containsKey(id)) {
      throw AcpError(
        AcpErrorCode.invalidParams,
        'Session is already active on this connection',
        {'sessionId': id},
      );
    }
    final cwd = _absoluteDirectory(params['cwd']);
    final SessionAssembly assembly;
    try {
      assembly = await sessionFactory(
        AcpSessionSpec(id: id, cwd: cwd, resume: true),
        options,
      );
    } on Object catch (error) {
      throw AcpError(
        AcpErrorCode.resourceNotFound,
        'Session not found: $error',
        {'sessionId': id},
      );
    }
    final session = _AgentSession(this, id, assembly, cwd, 1);
    _sessions[id] = session;
    _knownCwds.add(cwd);
    // Replay all committed history as session/update notifications before
    // answering the load request.
    session.replay();
    return session.configResult();
  }

  Future<Object?> _prompt(Map<String, Object?> params) async {
    _requireInitialized();
    final session = _sessionFor(params);
    final blocks = params['prompt'];
    if (blocks is! List || blocks.isEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'prompt must be a non-empty array',
      );
    }
    final text = _promptText(blocks);
    if (_protocolVersion == 2) {
      return session.promptV2(text, params);
    }
    return session.prompt(text);
  }

  Future<Object?> _setConfigOption(Map<String, Object?> params) async {
    _requireInitialized();
    final session = _sessionFor(params);
    return session.setConfigOption(params);
  }

  Future<Object?> _setMode(Map<String, Object?> params) async {
    _requireInitialized();
    if (_protocolVersion != 1) {
      throw const AcpError(
        AcpErrorCode.methodNotFound,
        'session/set_mode was removed in ACP v2; use session/set_config_option',
      );
    }
    final session = _sessionFor(params);
    return session.setMode(params);
  }

  Future<Object?> _closeSession(Map<String, Object?> params) async {
    _requireInitialized();
    final id = _sessionId(params);
    final session = _sessions.remove(id);
    if (session == null) return <String, Object?>{};
    if (_protocolVersion == 2) {
      await session.closeV2();
    } else {
      await session.dispose();
    }
    return <String, Object?>{};
  }

  Future<void> _cancel(Map<String, Object?> params) async {
    if (!_initialized) return;
    final id = params['sessionId'];
    if (id is! String) return;
    _sessions[id]?.cancel();
  }

  _AgentSession _sessionFor(Map<String, Object?> params) {
    final id = _sessionId(params);
    final session = _sessions[id];
    if (session == null) {
      throw AcpError(AcpErrorCode.resourceNotFound, 'Unknown session', {
        'sessionId': id,
      });
    }
    return session;
  }

  String _sessionId(Map<String, Object?> params) {
    final id = params['sessionId'];
    if (id is! String || id.isEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'sessionId must be a non-empty string',
      );
    }
    return id;
  }

  String _absoluteDirectory(Object? value) {
    if (value is! String || value.isEmpty || !p.isAbsolute(value)) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'cwd must be an absolute path',
      );
    }
    if (!Directory(value).existsSync()) {
      throw AcpError(
        AcpErrorCode.resourceNotFound,
        'Workspace does not exist: $value',
      );
    }
    return p.normalize(value);
  }

  String _promptText(List<dynamic> blocks) {
    final buffer = StringBuffer();
    for (final raw in blocks) {
      if (raw is! Map) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'Prompt content block must be an object',
        );
      }
      final block = Map<String, Object?>.from(raw);
      switch (block['type']) {
        case 'text':
          final text = block['text'];
          if (text is! String) {
            throw const AcpError(
              AcpErrorCode.invalidParams,
              'text content needs text',
            );
          }
          if (buffer.isNotEmpty) buffer.write('\n');
          buffer.write(text);
        case 'resource_link':
          final uri = block['uri'];
          final name = block['name'];
          if (uri is! String || name is! String) {
            throw const AcpError(
              AcpErrorCode.invalidParams,
              'resource_link needs uri and name',
            );
          }
          if (buffer.isNotEmpty) buffer.write('\n');
          buffer.write('Resource: $name ($uri)');
        default:
          throw AcpError(
            AcpErrorCode.invalidParams,
            'Unsupported prompt content type: ${block['type']}',
          );
      }
    }
    if (buffer.isEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'Prompt has no usable content',
      );
    }
    return buffer.toString();
  }

  String _newSessionId() {
    final random = Random.secure();
    final suffix = List.generate(
      12,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return 'sess_${DateTime.now().microsecondsSinceEpoch.toRadixString(16)}_$suffix';
  }
}

/// One live ACP session over one Tina assembly.
final class _AgentSession {
  _AgentSession(
    this._server,
    this.id,
    this.assembly,
    this.cwd,
    this.protocolVersion,
  ) : connection = assembly.host.connect();

  final AcpAgentServer _server;
  final String id;
  final SessionAssembly assembly;
  final String cwd;
  final int protocolVersion;
  final SessionConnection connection;
  bool get _isV2 => protocolVersion == 2;

  SessionObservation? _observation;
  void Function()? _observationRelease;
  int? _loopSub;
  StreamSubscription<ApprovalRequest>? _approvalSub;
  void Function()? _planRelease;
  void Function()? _modeRelease;
  StreamApprovalChannel? _approvals;
  PlansPlugin? _plans;
  ModePolicySource? _modeSource;

  bool _started = false;
  bool _replaying = false;
  bool _closed = false;
  bool _promptRunning = false;
  bool _v2Foreground = false;
  bool _v2Stopping = false;
  bool _holdV2Updates = false;
  final _pendingApprovals = <String, Object?>{};
  final _v2HeldUpdates = <Map<String, Object?>>[];
  final _activeV2Prompts = <String>{};
  final _v2Idempotency = <String, String>{};
  final _calls = <String, _CallState>{};
  final _activeToolIds = <String>{};
  int _nextMessage = 0;
  int _nextSyntheticTool = 0;
  String? _assistantMessageId;
  bool _streamedText = false;
  bool _streamedReasoning = false;

  SessionStatus get status => connection.status;

  ModePolicySource? _modePolicy() {
    for (final plugin in assembly.host.plugins) {
      if (plugin case final ModePolicySource source) return source;
    }
    return null;
  }

  Map<String, Object?> _configOptions() {
    final policy = _modePolicy();
    if (policy == null) {
      return _isV2
          ? {'configOptions': <Object?>[], 'availableCommands': <Object?>[]}
          : {};
    }
    final current = policy.modePolicy.mode.label;
    final option = <String, Object?>{
      _isV2 ? 'configId' : 'id': 'mode',
      'name': 'Mode',
      'description': 'Controls how Tina asks before acting',
      'category': 'mode',
      'type': 'select',
      'currentValue': current,
      'options': [
        {
          'value': 'approve',
          'name': 'Approve',
          'description': 'Ask before tools that need permission',
        },
        {
          'value': 'auto',
          'name': 'Auto',
          'description': 'Classify and auto-approve safe actions',
        },
      ],
    };
    if (_isV2) {
      return {
        'configOptions': [option],
        'availableCommands': <Object?>[],
      };
    }
    return {
      'configOptions': [option],
      'modes': {
        'currentModeId': current,
        'availableModes': [
          {
            'id': 'approve',
            'name': 'Approve',
            'description': 'Ask before tools that need permission',
          },
          {
            'id': 'auto',
            'name': 'Auto',
            'description': 'Classify and auto-approve safe actions',
          },
        ],
      },
    };
  }

  Map<String, Object?> configResult() => _configOptions();

  void _ensureStarted({bool replay = false}) {
    if (_started) return;
    _started = true;
    _modeSource = _modePolicy();
    _modeRelease = _modeSource?.modePolicy.observation.listen((mode) {
      if (_closed) return;
      if (!_isV2) {
        _update({
          'sessionUpdate': 'current_mode_update',
          'currentModeId': mode.label,
        });
        _update({'sessionUpdate': 'config_option_update', ..._configOptions()});
      } else {
        _update({
          'sessionUpdate': 'config_option_update',
          'configOptions': _configOptions()['configOptions'] ?? <Object?>[],
        });
      }
    });
    for (final plugin in assembly.host.plugins) {
      if (plugin is PlansPlugin) _plans = plugin;
      if (plugin is StreamApprovalChannel) _approvals = plugin;
    }
    if (_plans != null) {
      _planRelease = _plans!.observation.listen(() => _emitPlan());
    }
    if (_approvals != null) {
      _approvalSub = _approvals!.requests.listen(_onApproval);
    }
    final chat = assembly.host.plugins.whereType<ChatPlugin>().firstOrNull;
    _observation = chat?.observation.events;
    _replaying = replay;
    if (_observation != null) {
      _observationRelease = _observation!.listen(_onObservation);
    } else {
      _loopSub = assembly.host.session.loop.subscribe((entry, event) {
        if (event == LogEvent.replay) {
          if (replay) _replayEntry(entry);
        } else {
          _onCommittedEntry(entry);
        }
      });
    }
    _replaying = false;
    if (replay) _emitPlan();
  }

  void replay() {
    _ensureStarted(replay: true);
    // The observation's replay was synchronous. If the chat plugin was
    // absent the loop subscription above did the same work synchronously.
  }

  Future<Object?> prompt(String text) async {
    if (_closed) {
      throw const AcpError(AcpErrorCode.internalError, 'Session is closed');
    }
    if (_promptRunning) {
      throw const AcpError(-31001, 'Session is busy');
    }
    _ensureStarted();
    _promptRunning = true;
    _assistantMessageId = null;
    _streamedText = false;
    _streamedReasoning = false;
    _calls.clear();
    // Mirror our own input into the engine log so chat/notices and replay
    // agree with what the ACP client sent.
    try {
      final result = await connection.submit(text);
      if (result.stopReason == StopReason.cancelled) {
        return {'stopReason': 'cancelled'};
      }
      if (result.stopReason == StopReason.error) {
        throw AcpError(
          AcpErrorCode.internalError,
          result.detail.isEmpty ? 'Turn failed' : result.detail,
          {'sessionId': id},
        );
      }
      return {'stopReason': 'end_turn'};
    } on AcpError {
      rethrow;
    } on Object catch (error) {
      if (status.closed || _closed) {
        throw const AcpError(
          AcpErrorCode.requestCancelled,
          'Request cancelled',
        );
      }
      if (connection.status.cancellableWork.isEmpty && !status.running) {
        throw AcpError(AcpErrorCode.internalError, '$error', {'sessionId': id});
      }
      return {'stopReason': 'cancelled'};
    } finally {
      _promptRunning = false;
      _flushCommittedBuffers();
      _settlePendingApprovals();
    }
  }

  Future<Object?> promptV2(String text, Map<String, Object?> params) async {
    if (_closed) {
      throw const AcpError(AcpErrorCode.internalError, 'Session is closed');
    }
    _ensureStarted();
    final rawKey = params['idempotencyKey'];
    String? key;
    if (rawKey != null) {
      if (rawKey is! String || rawKey.isEmpty || rawKey.length > 255) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'idempotencyKey must be a string of 1..255 characters',
        );
      }
      key = rawKey;
      final existing = _v2Idempotency[key];
      if (existing != null) return {'messageId': existing};
    }
    final localId = 'acp-${_uuid()}';
    final SessionRequest request;
    try {
      request = connection.submitRequest(
        text,
        id: connection.requestWindow.id(localId),
      );
    } on Object catch (error) {
      throw AcpError(
        AcpErrorCode.internalError,
        'Prompt could not be accepted: $error',
      );
    }
    final current = request.snapshot;
    if (current.state == SessionRequestState.rejected) {
      throw AcpError(
        AcpErrorCode.invalidParams,
        current.result?.detail.isNotEmpty == true
            ? current.result!.detail
            : 'Prompt rejected',
        {'sessionId': id},
      );
    }
    final inputId = current.inputId;
    final messageId = inputId != null ? 'msg_user_$inputId' : _newMessageId();
    if (key != null) _v2Idempotency[key] = messageId;
    _update({
      'sessionUpdate': 'user_message',
      'messageId': messageId,
      'content': [
        {'type': 'text', 'text': text},
      ],
    });
    _activeV2Prompts.add(localId);
    if (!_v2Foreground) {
      _v2Foreground = true;
      _sendStateV2('running');
    }
    unawaited(() async {
      SessionRequestSnapshot settled;
      try {
        settled = await request.completed;
      } on Object catch (error) {
        settled = SessionRequestSnapshot(
          request.snapshot.id,
          SessionRequestState.failed,
          result: SessionResult(stopReason: StopReason.error, detail: '$error'),
        );
      }
      _finishV2Prompt(localId, settled);
    }());
    return {'messageId': messageId};
  }

  void _finishV2Prompt(String localId, SessionRequestSnapshot snapshot) {
    if (!_activeV2Prompts.remove(localId)) return;
    if (_activeV2Prompts.isNotEmpty) return;
    if (_closed) return;
    _v2Foreground = false;
    _v2Stopping = false;
    _flushCommittedBuffers();
    final result = snapshot.result;
    final cancelled =
        snapshot.state == SessionRequestState.cancelled ||
        result?.stopReason == StopReason.cancelled;
    final failed =
        !cancelled &&
        (snapshot.state == SessionRequestState.failed ||
            snapshot.state == SessionRequestState.rejected ||
            result?.stopReason == StopReason.error);
    final stopReason = cancelled
        ? 'cancelled'
        : failed
        ? 'error'
        : 'end_turn';
    final update = <String, Object?>{
      'sessionUpdate': 'state_update',
      'state': 'idle',
      'stopReason': stopReason,
      if (failed)
        'error': {
          'code': AcpErrorCode.internalError,
          'message': result?.detail.isNotEmpty == true
              ? result!.detail
              : 'Agent error',
        },
    };
    _sendStateV2Update(update);
  }

  Future<void> resumeV2({required bool replay}) async {
    _ensureStarted();
    if (replay) {
      _holdV2Updates = true;
      for (final entry in activeLog(assembly.host.session.loop.log)) {
        _replayEntryV2(entry);
      }
      _emitPlan(bypassHold: true);
      _sendUpdate({'sessionUpdate': 'replay_complete'});
    }
    // Current foreground state is always synchronized, even without replay.
    _sendUpdate({
      'sessionUpdate': 'state_update',
      'state': _v2Foreground ? 'running' : 'idle',
    });
    if (_holdV2Updates) {
      _holdV2Updates = false;
      final held = List<Map<String, Object?>>.of(_v2HeldUpdates);
      _v2HeldUpdates.clear();
      for (final update in held) {
        _sendUpdate(update);
      }
    }
  }

  Future<void> closeV2() async {
    cancel();
    final deadline = DateTime.now().add(const Duration(seconds: 5));
    while (_activeV2Prompts.isNotEmpty && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await dispose();
  }

  Future<Object?> setConfigOption(Map<String, Object?> params) async {
    final configId = params['configId'];
    final value = params['value'];
    if (configId != 'mode') {
      throw AcpError(
        AcpErrorCode.invalidParams,
        'Unknown or unsupported config option: $configId',
      );
    }
    if (_isV2) {
      final type = params['type'];
      if (type != 'id' || value is! String) {
        throw const AcpError(
          AcpErrorCode.invalidParams,
          'mode requires type "id" and a string value',
        );
      }
    }
    _setModeValue(value);
    final options = _configOptions();
    if (_isV2) {
      return {'configOptions': options['configOptions'] ?? <Object?>[]};
    }
    return options;
  }

  Future<Object?> setMode(Map<String, Object?> params) async {
    _setModeValue(params['modeId']);
    return <String, Object?>{};
  }

  void _setModeValue(Object? value) {
    if (value is! String) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'Mode value must be a string',
      );
    }
    final policy = _modePolicy();
    if (policy == null) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'Mode switching is unavailable',
      );
    }
    final selected = ModePlugin.parseMode(value);
    if (selected == null || !ModePlugin.modeWords.contains(selected.label)) {
      throw AcpError(AcpErrorCode.invalidParams, 'Unknown mode: $value');
    }
    policy.modePolicy.selectMode(
      selected,
      expectedMode: policy.modePolicy.mode,
    );
  }

  void cancel() {
    if (_closed) return;
    if (_isV2 && _activeV2Prompts.isNotEmpty) _v2Stopping = true;
    final work = status.cancellableWork.map((w) => w.id).toList();
    if (work.isNotEmpty) connection.cancel(work, reason: 'acp-cancel');
    _settlePendingApprovals();
  }

  void _settlePendingApprovals() {
    for (final entry in _pendingApprovals.entries.toList()) {
      if (_isV2 && entry.value != null) {
        _server._rpc.sendNotification(r'$/cancel_request', {
          'requestId': entry.value,
        });
      }
      _approvals?.respond(entry.key, ApprovalDecision.deny);
    }
    _pendingApprovals.clear();
  }

  void _sendStateV2(String state) {
    _update({'sessionUpdate': 'state_update', 'state': state});
  }

  void _sendStateV2Update(Map<String, Object?> update) {
    _update(update);
  }

  void _update(Map<String, Object?> update) {
    if (_closed) return;
    if (_isV2 && _holdV2Updates) {
      _v2HeldUpdates.add(update);
      return;
    }
    _sendUpdate(update);
  }

  void _sendUpdate(Map<String, Object?> update) {
    if (_closed) return;
    _server._rpc.sendNotification('session/update', {
      'sessionId': id,
      'update': update,
    });
  }

  void _onObservation(SessionObservationEvent event) {
    if (_closed) return;
    switch (event) {
      case ObservedEntry(:final entry, :final event):
        if (event == LogEvent.replay) {
          if (_replaying) _replayEntry(entry);
        } else if (!_replaying) {
          _onCommittedEntry(entry);
        }
      case ObservedModel(:final event):
        if (!_replaying) _onModelEvent(event);
      case ObservedActivity(:final activity):
        if (!_replaying) _onActivity(activity);
      case ObservedReset():
        break;
    }
  }

  void _onModelEvent(WatchEvent event) {
    switch (event) {
      case SawText(:final text) when text.isNotEmpty:
        _assistantMessageId ??= _newMessageId();
        _streamedText = true;
        _update({
          'sessionUpdate': 'agent_message_chunk',
          'messageId': _assistantMessageId,
          'content': {'type': 'text', 'text': text},
        });
      case SawThinking(:final text) when text.isNotEmpty:
        _assistantMessageId ??= _newMessageId();
        _streamedReasoning = true;
        _update({
          'sessionUpdate': 'agent_thought_chunk',
          'messageId': _assistantMessageId,
          'content': {'type': 'text', 'text': text},
        });
      default:
        break;
    }
  }

  void _onCommittedEntry(SessionEntry entry) {
    if (entry is MessageAppendedEntry) {
      final message = entry.message;
      if (message.role == Role.assistant) {
        final text = message.content
            .whereType<TextBlock>()
            .map((b) => b.text)
            .join();
        if (text.isNotEmpty && !_streamedText) {
          _assistantMessageId ??= _newMessageId();
          _update({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': _assistantMessageId,
            'content': {'type': 'text', 'text': text},
          });
        }
        if (message.reasoning.isNotEmpty && !_streamedReasoning) {
          _assistantMessageId ??= _newMessageId();
          final thoughtId = _assistantMessageId!;
          for (final thought in message.reasoning) {
            if (thought.text.isEmpty) continue;
            _update({
              'sessionUpdate': 'agent_thought_chunk',
              'messageId': thoughtId,
              'content': {'type': 'text', 'text': thought.text},
            });
          }
        }
        for (final block in message.content.whereType<ToolUseBlock>()) {
          _announceToolUse(block);
        }
        _streamedText = false;
        _streamedReasoning = false;
        _assistantMessageId = null;
      } else {
        for (final block in message.content.whereType<ToolResultBlock>()) {
          _finishToolFromResult(block);
        }
      }
    }
  }

  void _flushCommittedBuffers() {
    // The committed MessageAppendedEntry flushes the preview in normal
    // operation; this only clears per-turn tracking after an abrupt stop.
    _streamedText = false;
    _streamedReasoning = false;
    _assistantMessageId = null;
  }

  void _announceToolUse(ToolUseBlock block) {
    if (_calls.containsKey(block.id)) return;
    final call = ToolUse(
      id: block.id,
      name: block.name,
      input: Map<String, dynamic>.from(block.input),
      argumentsParseError: block.argumentsParseError,
    );
    final description = _observation?.describe(call);
    final kind = _toolKind(block.name);
    final title = description?.title ?? block.name;
    _calls[block.id] = _CallState(
      block.id,
      block.name,
      kind,
      title,
      block.input,
    );
    _activeToolIds.add(block.id);
    _update({
      'sessionUpdate': _isV2 ? 'tool_call_update' : 'tool_call',
      'toolCallId': block.id,
      'title': title,
      'name': block.name,
      'kind': kind,
      'status': 'pending',
      'rawInput': _jsonSafe(block.input),
      if (_locationsFor(block.input).isNotEmpty)
        'locations': _locationsFor(block.input),
    });
  }

  void _onActivity(ToolActivity activity) {
    final call = activity.call;
    var state = _calls[call.id];
    if (state == null) {
      _calls[call.id] = state = _CallState(
        call.id,
        call.name,
        _toolKind(call.name),
        call.name,
        call.input,
      );
      _activeToolIds.add(call.id);
      _update({
        'sessionUpdate': _isV2 ? 'tool_call_update' : 'tool_call',
        'toolCallId': call.id,
        'title': call.name,
        'name': call.name,
        'kind': state.kind,
        'status': 'pending',
        'rawInput': _jsonSafe(call.input),
      });
    }
    switch (activity) {
      case ToolStarted():
        state.status = 'in_progress';
        _update({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': call.id,
          'status': 'in_progress',
        });
      case ToolProgress(:final status):
        state.output = status;
        if (_isV2) {
          _update({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': call.id,
            'status': 'in_progress',
          });
        } else {
          _update({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': call.id,
            'status': 'in_progress',
            'content': [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': status},
              },
            ],
          });
        }
      case ToolOutput(:final text):
        state.output = _appendBounded(state.output, text);
        if (_isV2) {
          _update({
            'sessionUpdate': 'tool_call_content_chunk',
            'toolCallId': call.id,
            'content': {
              'type': 'content',
              'content': {'type': 'text', 'text': text},
            },
          });
        } else {
          _update({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': call.id,
            'status': 'in_progress',
            'content': [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': state.output},
              },
            ],
          });
        }
      case ToolFinished(:final result):
        if (state.finished) return;
        state.finished = true;
        state.status = result.isError ? 'failed' : 'completed';
        state.output = result.content;
        _activeToolIds.remove(call.id);
        _update({
          'sessionUpdate': 'tool_call_update',
          'toolCallId': call.id,
          'status': state.status,
          'rawOutput': result.content,
          'content': result.content.isEmpty
              ? <Object?>[]
              : [
                  {
                    'type': 'content',
                    'content': {'type': 'text', 'text': result.content},
                  },
                ],
        });
    }
  }

  void _finishToolFromResult(ToolResultBlock block) {
    final state = _calls[block.toolUseId];
    if (state?.finished == true) return;
    if (state != null) {
      state.finished = true;
      state.status = block.isError ? 'failed' : 'completed';
      _activeToolIds.remove(block.toolUseId);
    }
    _update({
      'sessionUpdate': 'tool_call_update',
      'toolCallId': block.toolUseId,
      'status': block.isError ? 'failed' : 'completed',
      'rawOutput': block.content,
      'content': block.content.isEmpty
          ? <Object?>[]
          : [
              {
                'type': 'content',
                'content': {'type': 'text', 'text': block.content},
              },
            ],
    });
  }

  Future<void> _onApproval(ApprovalRequest request) async {
    if (_closed) return;
    final toolCallId = _matchToolCall(request);
    final title = request.operation == request.target
        ? request.operation
        : '${request.operation} ${request.target}';
    final kind = _toolKindFromOperation(request.operation);
    if (!_calls.containsKey(toolCallId)) {
      _calls[toolCallId] = _CallState(
        toolCallId,
        request.operation,
        kind,
        title,
        const {},
      );
      _update({
        'sessionUpdate': _isV2 ? 'tool_call_update' : 'tool_call',
        'toolCallId': toolCallId,
        'title': title,
        'kind': kind,
        'status': 'pending',
      });
    }
    final wasWaiting = _pendingApprovals.isNotEmpty;
    _pendingApprovals[request.id] = null;
    if (_isV2 && !wasWaiting && _v2Foreground && !_v2Stopping) {
      _update({'sessionUpdate': 'state_update', 'state': 'requires_action'});
    }
    final toolCall = {
      'toolCallId': toolCallId,
      'title': title,
      'kind': kind,
      'status': 'pending',
    };
    final description = request.details['permission_scope'] == 'consult'
        ? ToolDescription.fromJson(request.details['description'])
        : null;
    final reason = [
      request.reason,
      if (description != null)
        for (final field in description.fields.entries)
          '${field.key}: ${field.value}',
    ].join('\n');
    final params = _isV2
        ? {
            'sessionId': id,
            'title': title,
            if (reason.isNotEmpty) 'description': reason,
            'subject': {'type': 'tool_call', 'toolCall': toolCall},
            'options': [
              {
                'optionId': 'allow-once',
                'name': 'Allow once',
                'kind': 'allow_once',
              },
              {
                'optionId': 'reject-once',
                'name': 'Reject',
                'kind': 'reject_once',
              },
            ],
          }
        : {
            'sessionId': id,
            'toolCall': {
              ...toolCall,
              if (description != null) 'title': '$title\n$reason',
            },
            'options': [
              {
                'optionId': 'allow-once',
                'name': 'Allow once',
                'kind': 'allow_once',
              },
              {
                'optionId': 'reject-once',
                'name': 'Reject',
                'kind': 'reject_once',
              },
            ],
          };
    Object? response;
    try {
      response = await _server._rpc.sendRequest(
        'session/request_permission',
        Map<String, Object?>.from(params),
        (rpcId) {
          if (_pendingApprovals.containsKey(request.id)) {
            _pendingApprovals[request.id] = rpcId;
          }
        },
      );
    } on Object {
      response = null;
    } finally {
      _pendingApprovals.remove(request.id);
    }
    if (_isV2 &&
        _pendingApprovals.isEmpty &&
        _v2Foreground &&
        !_v2Stopping &&
        !_closed) {
      _update({'sessionUpdate': 'state_update', 'state': 'running'});
    }
    var allow = false;
    if (response is Map) {
      final outcome = response['outcome'];
      if (outcome is Map &&
          outcome['outcome'] == 'selected' &&
          outcome['optionId'] == 'allow-once') {
        allow = true;
      }
    }
    _approvals?.respond(
      request.id,
      allow ? ApprovalDecision.allow : ApprovalDecision.deny,
    );
  }

  String _matchToolCall(ApprovalRequest request) {
    final tool = request.details['tool'];
    if (tool is Map) {
      final name = tool['name'];
      final input = tool['input'];
      for (final state in _calls.values.toList().reversed) {
        if (state.finished) continue;
        if (state.name == name && _jsonEquals(state.input, input)) {
          return state.id;
        }
      }
    }
    return 'perm_${++_nextSyntheticTool}';
  }

  void _emitPlan({bool bypassHold = false}) {
    final plans = _plans;
    if (plans == null || _closed) return;
    final state = plans.observation.state;
    if (state.items.isEmpty) return;
    final entries = <Map<String, Object?>>[];
    void add(PlanEntryItem item, {int depth = 0}) {
      entries.add({
        'content': '${'  ' * depth}${item.text}',
        'priority': 'medium',
        'status':
            item.state == 'pending' ||
                item.state == 'in_progress' ||
                item.state == 'completed'
            ? item.state
            : 'pending',
      });
      for (final child in item.children) {
        add(child, depth: depth + 1);
      }
    }

    for (final item in state.items) {
      add(item);
    }
    final update = _isV2
        ? {
            'sessionUpdate': 'plan_update',
            'plan': {'type': 'items', 'planId': 'plan-1', 'entries': entries},
          }
        : {'sessionUpdate': 'plan', 'entries': entries};
    if (bypassHold) {
      _sendUpdate(update);
    } else {
      _update(update);
    }
  }

  void _replayEntry(SessionEntry entry) {
    if (entry is InputRecordedEntry && entry.human && entry.text.isNotEmpty) {
      _update({
        'sessionUpdate': 'user_message_chunk',
        'messageId': 'replay_user_${entry.seq}',
        'content': {'type': 'text', 'text': entry.text},
      });
      return;
    }
    if (entry is MessageAppendedEntry) {
      final message = entry.message;
      final messageId = 'replay_${message.role.name}_${entry.seq}';
      if (message.role == Role.assistant) {
        for (final text in message.content.whereType<TextBlock>()) {
          if (text.text.isEmpty) continue;
          _update({
            'sessionUpdate': 'agent_message_chunk',
            'messageId': messageId,
            'content': {'type': 'text', 'text': text.text},
          });
        }
        for (final thought in message.reasoning) {
          if (thought.text.isEmpty) continue;
          _update({
            'sessionUpdate': 'agent_thought_chunk',
            'messageId': 'thought_$messageId',
            'content': {'type': 'text', 'text': thought.text},
          });
        }
        for (final block in message.content.whereType<ToolUseBlock>()) {
          final description = _observation?.describe(
            ToolUse(id: block.id, name: block.name, input: block.input),
          );
          final kind = _toolKind(block.name);
          _calls[block.id] = _CallState(
            block.id,
            block.name,
            kind,
            description?.title ?? block.name,
            block.input,
          );
          _update({
            'sessionUpdate': 'tool_call',
            'toolCallId': block.id,
            'title': description?.title ?? block.name,
            'name': block.name,
            'kind': kind,
            'status': 'pending',
            'rawInput': _jsonSafe(block.input),
            if (_locationsFor(block.input).isNotEmpty)
              'locations': _locationsFor(block.input),
          });
        }
      } else {
        for (final block in message.content.whereType<ToolResultBlock>()) {
          _update({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': block.toolUseId,
            'status': block.isError ? 'failed' : 'completed',
            'rawOutput': block.content,
            'content': block.content.isEmpty
                ? <Object?>[]
                : [
                    {
                      'type': 'content',
                      'content': {'type': 'text', 'text': block.content},
                    },
                  ],
          });
        }
      }
    }
  }

  void _replayEntryV2(SessionEntry entry) {
    if (entry is InputRecordedEntry && entry.human && entry.text.isNotEmpty) {
      _sendUpdate({
        'sessionUpdate': 'user_message',
        'messageId': 'msg_user_${entry.turnId}',
        'content': [
          {'type': 'text', 'text': entry.text},
        ],
      });
      return;
    }
    if (entry is MessageAppendedEntry) {
      final message = entry.message;
      if (message.role == Role.assistant) {
        final text = message.content
            .whereType<TextBlock>()
            .map((b) => b.text)
            .join();
        if (text.isNotEmpty) {
          _sendUpdate({
            'sessionUpdate': 'agent_message',
            'messageId': 'replay_agent_${entry.seq}',
            'content': [
              {'type': 'text', 'text': text},
            ],
          });
        }
        final thought = message.reasoning.map((r) => r.text).join();
        if (thought.isNotEmpty) {
          _sendUpdate({
            'sessionUpdate': 'agent_thought',
            'messageId': 'replay_thought_${entry.seq}',
            'content': [
              {'type': 'text', 'text': thought},
            ],
          });
        }
        for (final block in message.content.whereType<ToolUseBlock>()) {
          final description = _observation?.describe(
            ToolUse(id: block.id, name: block.name, input: block.input),
          );
          final kind = _toolKind(block.name);
          final title = description?.title ?? block.name;
          _calls[block.id] = _CallState(
            block.id,
            block.name,
            kind,
            title,
            block.input,
          );
          _sendUpdate({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': block.id,
            'title': title,
            'name': block.name,
            'kind': kind,
            'status': 'pending',
            'rawInput': _jsonSafe(block.input),
            if (_locationsFor(block.input).isNotEmpty)
              'locations': _locationsFor(block.input),
          });
        }
      } else {
        for (final block in message.content.whereType<ToolResultBlock>()) {
          _sendUpdate({
            'sessionUpdate': 'tool_call_update',
            'toolCallId': block.toolUseId,
            'status': block.isError ? 'failed' : 'completed',
            'rawOutput': block.content,
            'content': block.content.isEmpty
                ? <Object?>[]
                : [
                    {
                      'type': 'content',
                      'content': {'type': 'text', 'text': block.content},
                    },
                  ],
          });
        }
      }
    }
  }

  String _newMessageId() => 'msg_${id}_${++_nextMessage}';

  String _uuid() {
    final random = Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  List<Map<String, Object?>> _locationsFor(Map<String, dynamic> input) {
    final locations = <Map<String, Object?>>[];
    for (final key in const ['path', 'file_path', 'file', 'target']) {
      final value = input[key];
      if (value is! String || value.isEmpty) continue;
      final path = p.isAbsolute(value)
          ? p.normalize(value)
          : p.normalize(p.join(cwd, value));
      if (!locations.any((l) => l['path'] == path)) {
        locations.add({'path': path});
      }
    }
    return locations;
  }

  String _toolKind(String name) {
    final lower = name.toLowerCase();
    if (lower.contains('read') ||
        lower == 'ls' ||
        lower.contains('stat') ||
        lower.contains('cat')) {
      return 'read';
    }
    if (lower.contains('write') ||
        lower.contains('edit') ||
        lower.contains('patch') ||
        lower.contains('replace')) {
      return 'edit';
    }
    if (lower.contains('delete') || lower.contains('remove')) return 'delete';
    if (lower.contains('move') || lower.contains('rename')) return 'move';
    if (lower.contains('search') ||
        lower.contains('grep') ||
        lower.contains('glob') ||
        lower.contains('find')) {
      return 'search';
    }
    if (lower.contains('bash') ||
        lower.contains('shell') ||
        lower.contains('exec') ||
        lower.contains('process') ||
        lower.contains('command')) {
      return 'execute';
    }
    if (lower.contains('web') ||
        lower.contains('fetch') ||
        lower.contains('browser'))
      return 'fetch';
    if (lower.contains('plan')) return 'think';
    return 'other';
  }

  String _toolKindFromOperation(String operation) {
    final lower = operation.toLowerCase();
    if (lower.contains('read')) return 'read';
    if (lower.contains('write') ||
        lower.contains('edit') ||
        lower.contains('create'))
      return 'edit';
    if (lower.contains('delete') || lower.contains('remove')) return 'delete';
    if (lower.contains('command') || lower.contains('execute'))
      return 'execute';
    if (lower.contains('search')) return 'search';
    return 'other';
  }

  Future<void> dispose() async {
    if (_closed) return;
    _closed = true;
    _settlePendingApprovals();
    _observationRelease?.call();
    if (_loopSub != null) {
      assembly.host.session.loop.unsubscribe(_loopSub!);
      _loopSub = null;
    }
    unawaited(_approvalSub?.cancel());
    _planRelease?.call();
    _modeRelease?.call();
    connection.close();
    try {
      await assembly.shutdown();
    } catch (_) {
      /* Shutdown is best effort after the client left. */
    }
  }
}

final class _CallState {
  _CallState(this.id, this.name, this.kind, this.title, this.input);
  final String id, name, kind, title;
  final Map<String, dynamic> input;
  String status = 'pending';
  String output = '';
  bool finished = false;
}

String _appendBounded(String existing, String next) {
  const limit = 65536;
  final combined = '$existing$next';
  return combined.length <= limit
      ? combined
      : combined.substring(combined.length - limit);
}

bool _jsonEquals(Object? a, Object? b) {
  try {
    return _encodeCanonical(a) == _encodeCanonical(b);
  } catch (_) {
    return false;
  }
}

String _encodeCanonical(Object? value) {
  if (value is Map) {
    final entries =
        value.entries
            .map((e) => '${e.key}:${_encodeCanonical(e.value)}')
            .toList()
          ..sort();
    return '{${entries.join(',')}}';
  }
  if (value is List) return '[${value.map(_encodeCanonical).join(',')}]';
  return '$value';
}

Object? _jsonSafe(Object? value) {
  if (value == null || value is String || value is bool || value is int) {
    return value;
  }
  if (value is double) return value.isFinite ? value : null;
  if (value is List) return value.map(_jsonSafe).toList();
  if (value is Map) {
    return {
      for (final entry in value.entries)
        if (entry.key is String) entry.key: _jsonSafe(entry.value),
    };
  }
  return '$value';
}

final class _StderrAssemblyWriter implements AssemblyWriter {
  const _StderrAssemblyWriter();
  @override
  void writeln([String? line]) => stderr.writeln(line ?? '');
}

void _stderrLog(String message, [Object? error, StackTrace? stack]) {
  stderr.writeln('$message${error == null ? '' : ': $error'}');
  if (stack != null) stderr.writeln(stack);
}
