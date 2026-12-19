/// The client-side [SessionConnection] projection of one ACP agent session.
///
/// The external agent owns the conversation and tools. This class maps its
/// v1 `session/update` notifications and `session/request_permission`
/// requests into the same snapshot/history surface Tina's TUI already
/// renders (chat, plans, active tools, approvals), without constructing a
/// local Tina agent loop.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:tina_core/tina_core.dart'
    show
        Message,
        ReasoningBlock,
        Role,
        SessionEntry,
        TextBlock,
        ToolResultBlock,
        ToolUseBlock,
        InputRecordedEntry,
        MessageAppendedEntry;
import 'package:tina_engine_2/tina_engine_2.dart' show Input, StopReason;
import 'package:tina_host/tina_host.dart';

import 'acp_jsonrpc.dart';

/// One permission request from the external agent awaiting a client answer.
final class AcpPermissionRequest {
  AcpPermissionRequest({
    required this.id,
    required this.rpcId,
    required this.title,
    required this.description,
    required this.toolCallId,
    required this.toolTitle,
    required this.toolKind,
    required this.options,
  });
  final String id;
  final Object rpcId;
  final String title;
  final String? description;
  final String toolCallId;
  final String toolTitle;
  final String toolKind;
  final List<AcpPermissionOption> options;
  final Completer<Map<String, Object?>> _answer =
      Completer<Map<String, Object?>>();

  Future<Map<String, Object?>> get result => _answer.future;
}

final class AcpPermissionOption {
  const AcpPermissionOption({
    required this.optionId,
    required this.name,
    required this.kind,
  });
  final String optionId, name, kind;
}

/// Pending ACP permission asks and the answers the TUI's permission view sends.
final class AcpPermissionClient {
  AcpPermissionClient._(this._owner);
  final AcpClientConnection _owner;

  List<AcpPermissionRequest> get pending =>
      List.unmodifiable(_owner._permissions.values);

  void Function() listen(void Function(List<AcpPermissionRequest>) listener) {
    final key = Object();
    _owner._permissionListeners[key] = listener;
    try {
      listener(pending);
    } catch (_) {
      _owner._permissionListeners.remove(key);
      rethrow;
    }
    return () => _owner._permissionListeners.remove(key);
  }

  bool respond(String id, String optionId) =>
      _owner._answerPermission(id, optionId: optionId);

  bool cancel(String id) => _owner._answerPermission(id);
}

final class AcpClientConnection implements SessionConnection {
  AcpClientConnection({
    required this.rpc,
    required this.sessionId,
    required this.cwd,
    this.agentName = 'acp-agent',
    this.agentVersion = '',
    this.protocolVersion = 1,
  }) : _epoch = _randomHex(16) {
    _permissionClient = AcpPermissionClient._(this);
    _questionClient = _AcpQuestionClient(this);
    rpc.onNotification('session/update', _onUpdate);
    rpc.onNotification(r'$/cancel_request', _onCancelRequest);
    rpc.onRequestWithId('session/request_permission', _onPermissionRequest);
  }

  final AcpConnection rpc;
  final String sessionId;
  final String cwd;
  final String agentName;
  final String agentVersion;
  final int protocolVersion;
  final String _epoch;
  bool get _isV2 => protocolVersion == 2;

  late final AcpPermissionClient _permissionClient;
  late final _AcpQuestionClient _questionClient;
  AcpPermissionClient get permissions => _permissionClient;

  final _requests = <String, _AcpRequest>{};
  final _entries = <Map<String, Object?>>[];
  final _notices = <SessionNotice>[];
  final _activeTools = <String, Map<String, Object?>>{};
  final _agentCommands = <SessionCommand>[];
  final _inputHistory = <String>[];
  final _tools = <String, _ClientTool>{};
  final _permissions = <String, AcpPermissionRequest>{};
  final _v2Pending = <_AcpRequest>[];
  // A prompt can receive its first updates before its RPC returns.
  // An idle from an older prompt cannot settle a pending submission.
  // A user_message identifies an insertion even before its RPC returns.
  // Associate an early idle with those message IDs until we can match
  // them to requests. Agents omitting user_message get a single-request
  // fallback in _v2AwaitingAck.
  final _v2AwaitingAck = <_AcpRequest, Map<String, Object?>?>{};
  final _unconfirmedMessages = <String, Map<String, Object?>?>{};
  final _statusListeners = <Object, void Function(SessionStatus)>{};
  final _permissionListeners =
      <Object, void Function(List<AcpPermissionRequest>)>{};
  final _attachments = <_AcpAttachment>{};

  int _revision = 0;
  int _seq = -1;
  int _nextPermission = 0;
  bool _pendingNotify = false;
  bool _closed = false;
  bool _running = false;
  bool _stopping = false;
  String _model = 'acp';
  String? _activeTurn;
  String? _assistantMessageId;
  String _assistantText = '';
  String _assistantThought = '';
  List<Map<String, Object?>> _preview = const [];
  List<Map<String, Object?>> _planItems = const [];
  String? _planApproval;

  bool get isClosed => _closed;
  late final ClientAccess access = ClientAccess(
    checkActive: () {
      if (_closed) throw StateError('ACP client connection is closed');
    },
  );

  /// Applies the initial config options returned by `session/new`.
  void applyConfigOptions(Object? options) => _onConfigOptions(options);

  /// Applies the initial command list returned by `session/new`.
  void applyAvailableCommands(Object? commands) => _onCommands(commands);

  /// Adds a visible client-side notice for connection/process state.
  void addAgentNotice(String text) {
    if (_closed) return;
    _notices.add(
      SessionNotice.of(seq: _notices.length, afterHistorySeq: _seq, text: text),
    );
    _touch();
  }

  @override
  SessionRole get role => SessionRole.controller;
  @override
  bool get canControl => !_closed;
  @override
  QuestionClient get questions => _questionClient;

  SessionStatus get status => SessionStatus(
    id: sessionId,
    model: _model,
    workingDirectory: cwd,
    running: _running,
    busy: _running,
    acceptsInput: !_running && !_closed,
    pendingInputCount: 0,
    stopping: _stopping,
    closed: _closed,
    cancellableWork: _running
        ? const [SessionWork('prompt', 'turn')]
        : const [],
  );

  @override
  List<String> get inputHistory => List.unmodifiable(_inputHistory);

  @override
  List<SessionCommand> get commands => List.unmodifiable([
    const SessionCommand('quit', 'exit Tina', allowWhileRunning: true),
    for (final command in _agentCommands)
      if (command.name != 'quit') command,
  ]);

  @override
  SessionCommandCall? commandFor(String line) {
    final trimmed = line.trim();
    if (!trimmed.startsWith('/')) return null;
    final rest = trimmed.substring(1);
    final split = RegExp(r'\s').firstMatch(rest);
    final name = split == null ? rest : rest.substring(0, split.start);
    for (final command in commands) {
      if (command.name == name) {
        return SessionCommandCall(
          command,
          split == null ? '' : rest.substring(split.end).trim(),
        );
      }
    }
    return null;
  }

  @override
  Future<List<String>> completeCommand(String name, String prefix) async =>
      const [];

  @override
  SessionAttachment attach() {
    _checkOpen();
    final attachment = _AcpAttachment(this, _snapshot());
    _attachments.add(attachment);
    return attachment;
  }

  @override
  SessionHistoryPage history({
    required SessionSnapshot snapshot,
    int afterSeq = -1,
    int limit = 128,
  }) {
    _checkOpen();
    final start = (afterSeq + 1).clamp(0, _entries.length);
    final end = (start + limit).clamp(0, _entries.length);
    final page = _entries.sublist(start, end);
    final next = page.isEmpty
        ? afterSeq
        : ((page.last['seq'] as num?)?.toInt() ?? (start + page.length - 1));
    return SessionHistoryPage.of(
      epoch: _epoch,
      throughSeq: _entries.isEmpty ? -1 : _entries.length - 1,
      nextAfterSeq: next,
      hasMore: next < _entries.length - 1,
      entries: page,
    );
  }

  @override
  SessionNoticePage notices({
    required SessionSnapshot snapshot,
    int afterSeq = -1,
    int limit = 128,
  }) {
    _checkOpen();
    final start = (afterSeq + 1).clamp(0, _notices.length);
    final end = (start + limit).clamp(0, _notices.length);
    final page = _notices.sublist(start, end);
    final next = page.isEmpty ? afterSeq : page.last.seq;
    return SessionNoticePage.of(
      entries: page,
      nextAfterSeq: next,
      hasMore: next < _notices.length - 1,
    );
  }

  @override
  SessionRequestWindow get requestWindow => SessionRequestWindow(_epoch, 0);

  @override
  SessionRequest? request(SessionRequestId id) => _requests[id.value];

  @override
  SessionRequest submitRequest(String line, {required SessionRequestId id}) {
    _checkOpen();
    final existing = _requests[id.value];
    if (existing != null) return existing;
    final request = _AcpRequest(id.value, this);
    _requests[id.value] = request;
    unawaited(_isV2 ? _runPromptV2(request, line) : _runPrompt(request, line));
    return request;
  }

  @override
  Future<SessionResult> submit(String line) async {
    final request = submitRequest(
      line,
      id: requestWindow.id('p-${_requests.length + 1}'),
    );
    final snapshot = await request.completed;
    return snapshot.result ?? const SessionResult();
  }

  @override
  SessionRequest submitOperation(
    String plugin,
    String operation, {
    Map<String, Object?> arguments = const {},
    required SessionRequestId id,
  }) {
    throw UnsupportedError('ACP client sessions have no Tina operations');
  }

  @override
  SessionOutputPage output(SessionRequestId id, {int afterSeq = -1}) =>
      SessionOutputPage(const [], -1, false);

  @override
  bool offerInput(String line) => false;

  @override
  Future<SessionResult>? offerCommand(String line) => null;

  @override
  bool cancel(Iterable<String> workIds, {String reason = 'client'}) {
    if (_closed || !_running) return false;
    if (!_isV2) _cancelPermissions();
    rpc.sendNotification('session/cancel', {'sessionId': sessionId});
    return true;
  }

  @override
  void Function() listen(void Function(SessionStatus) listener) {
    _checkOpen();
    final key = Object();
    _statusListeners[key] = listener;
    try {
      listener(status);
    } catch (_) {
      _statusListeners.remove(key);
      rethrow;
    }
    return () => _statusListeners.remove(key);
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _cancelPermissions();
    for (final attachment in _attachments.toList()) {
      attachment._complete();
    }
    _attachments.clear();
    for (final request in _requests.values) {
      request._fail('Connection closed');
    }
    _notifyNow();
  }

  void _checkOpen() {
    if (_closed) throw StateError('ACP client connection is closed');
  }

  Future<void> _runPrompt(_AcpRequest request, String line) async {
    if (_closed) {
      request._fail('Connection closed');
      return;
    }
    if (_running) {
      request._reject('Session is busy');
      return;
    }
    _running = true;
    _stopping = false;
    _activeTurn = request.id;
    _inputHistory.add(line);
    _addEntry(
      InputRecordedEntry(
        turnId: request.id,
        text: line,
        human: true,
        at: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    request._markRunning();
    _touch();
    try {
      final response = await rpc.sendRequest('session/prompt', {
        'sessionId': sessionId,
        'prompt': [
          {'type': 'text', 'text': line},
        ],
      });
      _flushAssistantMessage();
      final stop = response is Map ? response['stopReason'] : null;
      if (stop == 'cancelled') {
        request._finish(
          SessionRequestState.cancelled,
          const SessionResult(stopReason: StopReason.cancelled),
        );
      } else if (stop == 'end_turn' || stop == null) {
        request._finish(
          SessionRequestState.completed,
          const SessionResult(stopReason: StopReason.complete),
        );
      } else {
        request._finish(
          SessionRequestState.completed,
          SessionResult(
            stopReason: StopReason.error,
            detail: 'Agent stopped: $stop',
          ),
        );
      }
    } on AcpError catch (error) {
      _flushAssistantMessage();
      if (error.code == AcpErrorCode.requestCancelled) {
        request._finish(
          SessionRequestState.cancelled,
          const SessionResult(stopReason: StopReason.cancelled),
        );
      } else {
        request._finish(
          SessionRequestState.failed,
          SessionResult(stopReason: StopReason.error, detail: error.message),
        );
      }
    } catch (error) {
      _flushAssistantMessage();
      request._finish(
        SessionRequestState.failed,
        SessionResult(stopReason: StopReason.error, detail: '$error'),
      );
    } finally {
      _running = false;
      _activeTurn = null;
      _cancelPermissions();
      _touch();
    }
  }

  Future<void> _runPromptV2(_AcpRequest request, String line) async {
    if (_closed) {
      request._fail('Connection closed');
      return;
    }
    _running = true;
    _stopping = false;
    _activeTurn = request.id;
    _inputHistory.add(line);
    _v2Pending.add(request);
    _v2AwaitingAck[request] = null;
    request._markRunning();
    _touch();
    try {
      final ack = await rpc.sendRequest('session/prompt', {
        'sessionId': sessionId,
        'prompt': [
          {'type': 'text', 'text': line},
        ],
        'idempotencyKey': _randomHex(16),
      });
      final fallback = _v2AwaitingAck.remove(request);
      final id = ack is Map ? ack['messageId'] : null;
      final early = _unconfirmedMessages.remove(id) ?? fallback;
      if (early != null) _finishV2Pending([request], early);
    } catch (error) {
      _v2AwaitingAck.remove(request);
      _v2Pending.remove(request);
      if (error is AcpError && error.code == AcpErrorCode.requestCancelled) {
        request._finish(
          SessionRequestState.cancelled,
          const SessionResult(stopReason: StopReason.cancelled),
        );
      } else {
        request._finish(
          SessionRequestState.failed,
          SessionResult(
            stopReason: StopReason.error,
            detail: error is AcpError ? error.message : '$error',
          ),
        );
      }
      if (_v2Pending.isEmpty) _flushAssistantMessage();
      _refreshV2Activity();
    } finally {
      if (_v2AwaitingAck.isEmpty) _unconfirmedMessages.clear();
    }
  }

  void _refreshV2Activity() {
    _running = _v2Pending.isNotEmpty;
    _activeTurn = _v2Pending.lastOrNull?.id;
    _touch();
  }

  void _onStateUpdate(Map<String, Object?> update) {
    final state = update['state'];
    if (state == 'idle') {
      final accepted = _v2Pending
          .where((r) => !_v2AwaitingAck.containsKey(r))
          .toList();
      _unconfirmedMessages.updateAll((_, idle) => idle ?? update);
      if (_unconfirmedMessages.isEmpty && _v2Pending.length == 1 &&
          accepted.isEmpty) {
        _v2AwaitingAck[_v2Pending.single] = update;
      }
      _finishV2Pending(accepted, update);
      return;
    }
    if (state == 'running' || state == 'requires_action') {
      _v2AwaitingAck.updateAll((_, _) => null);
      _running = true;
      _touch();
    }
  }

  void _finishV2Pending(
    List<_AcpRequest> pending,
    Map<String, Object?> update,
  ) {
    final stop = update['stopReason'];
    final rawError = update['error'];
    final error = rawError is Map ? rawError : null;
    _flushAssistantMessage();
    _v2Pending.removeWhere(pending.contains);
    for (final request in pending) {
      if (request.snapshot.terminal) continue;
      if (stop == 'cancelled') {
        request._finish(
          SessionRequestState.cancelled,
          const SessionResult(stopReason: StopReason.cancelled),
        );
      } else if (stop == 'error') {
        final message = error?['message'];
        request._finish(
          SessionRequestState.failed,
          SessionResult(
            stopReason: StopReason.error,
            detail: message is String && message.isNotEmpty
                ? message
                : 'Agent error',
          ),
        );
      } else {
        request._finish(
          SessionRequestState.completed,
          SessionResult(
            stopReason: StopReason.complete,
            detail: stop == null || stop == 'end_turn'
                ? ''
                : 'Agent stopped: $stop',
          ),
        );
      }
    }
    _refreshV2Activity();
  }

  void _onCancelRequest(Map<String, Object?> params) {
    final requestId = params['requestId'];
    final match = _permissions.values
        .where((request) => _sameRpcId(request.rpcId, requestId))
        .firstOrNull;
    if (match != null) _answerPermission(match.id);
  }

  Future<Object?> _onPermissionRequest(
    Object rpcId,
    Map<String, Object?> params,
  ) async {
    if (_closed) {
      return {
        'outcome': {'outcome': 'cancelled'},
      };
    }
    final requestedSession = params['sessionId'];
    if (requestedSession != null && requestedSession != sessionId) {
      throw AcpError(AcpErrorCode.resourceNotFound, 'Unknown session', {
        'sessionId': requestedSession,
      });
    }
    final rawOptions = params['options'];
    if (rawOptions is! List || rawOptions.isEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'request_permission needs at least one option',
      );
    }
    final options = <AcpPermissionOption>[];
    for (final raw in rawOptions) {
      if (raw is! Map) continue;
      final optionId = raw['optionId'];
      final name = raw['name'];
      final kind = raw['kind'];
      if (optionId is! String || name is! String || kind is! String) continue;
      options.add(
        AcpPermissionOption(optionId: optionId, name: name, kind: kind),
      );
    }
    if (options.isEmpty) {
      throw const AcpError(
        AcpErrorCode.invalidParams,
        'request_permission options are malformed',
      );
    }
    Map<String, Object?> tool;
    String title;
    String? description;
    if (_isV2) {
      title = _plainText(
        params['title'] is String
            ? params['title'] as String
            : 'Permission request',
      );
      description = params['description'] is String
          ? _plainText(params['description'] as String)
          : null;
      final subject = params['subject'];
      tool = const <String, Object?>{};
      if (subject is Map) {
        if (subject['type'] == 'tool_call' && subject['toolCall'] is Map) {
          tool = Map<String, Object?>.from(subject['toolCall'] as Map);
        } else if (subject['type'] == 'command') {
          final command = subject['command'];
          tool = {
            'toolCallId': '${subject['toolCallId'] ?? ''}',
            'title': command is String ? command : title,
            'kind': 'execute',
          };
        }
      }
    } else {
      final toolCall = params['toolCall'];
      tool = toolCall is Map
          ? Map<String, Object?>.from(toolCall)
          : const <String, Object?>{};
      title = _plainText((tool['title'] as String?) ?? 'Permission request');
      description = params['description'] is String
          ? _plainText(params['description'] as String)
          : null;
    }
    final id = 'perm_${++_nextPermission}';
    final known = _tools[tool['toolCallId']];
    final toolTitle =
        known?.title ??
        (tool['title'] is String ? tool['title'] as String : title);
    final request = AcpPermissionRequest(
      id: id,
      rpcId: rpcId,
      title: title,
      description: description,
      toolCallId: '${tool['toolCallId'] ?? ''}',
      toolTitle: toolTitle,
      toolKind: '${tool['kind'] ?? known?.kind ?? 'other'}',
      options: List.unmodifiable(options),
    );
    _permissions[id] = request;
    _touch();
    return request.result;
  }

  bool _answerPermission(String id, {String? optionId}) {
    final request = _permissions.remove(id);
    if (request == null) return false;
    if (!request._answer.isCompleted) {
      request._answer.complete(
        optionId == null
            ? {
                'outcome': {'outcome': 'cancelled'},
              }
            : {
                'outcome': {'outcome': 'selected', 'optionId': optionId},
              },
      );
    }
    _touch();
    return true;
  }

  void _cancelPermissions() {
    for (final id in _permissions.keys.toList()) {
      _answerPermission(id);
    }
  }

  void _onUpdate(Map<String, Object?> params) {
    if (_closed) return;
    final sid = params['sessionId'];
    if (sid != null && sid != sessionId) return;
    final raw = params['update'];
    if (raw is! Map) return;
    final update = Map<String, Object?>.from(raw);
    switch (update['sessionUpdate']) {
      case 'user_message':
        final id = update['messageId'];
        if (id is String && _v2AwaitingAck.isNotEmpty) {
          _unconfirmedMessages.putIfAbsent(id, () => null);
          _v2AwaitingAck.updateAll((_, _) => null);
        }
        _onUserMessage(update);
      case 'user_message_chunk':
        _onUserChunk(update);
      case 'agent_message':
        _onAgentMessage(update, thought: false);
      case 'agent_thought':
        _onAgentMessage(update, thought: true);
      case 'agent_message_chunk':
        _onAgentChunk(update, thought: false);
      case 'agent_thought_chunk':
        _onAgentChunk(update, thought: true);
      case 'tool_call':
        _onToolCall(update);
      case 'tool_call_update':
        _onToolCallUpdate(update);
      case 'tool_call_content_chunk':
        _onToolContentChunk(update);
      case 'state_update':
        _onStateUpdate(update);
      case 'replay_complete':
        break;
      case 'terminal_update':
      case 'terminal_output_chunk':
        break;
      case 'plan':
        _onPlan(update['entries'], remove: false);
      case 'plan_update':
        final plan = update['plan'];
        if (plan is Map && plan['type'] == 'items') {
          _onPlan(plan['entries'], remove: false);
        }
      case 'plan_removed':
        _planItems = const [];
        _planApproval = 'none';
        _touch();
      case 'available_commands_update':
        _onCommands(update['availableCommands']);
      case 'config_option_update':
        _onConfigOptions(update['configOptions']);
      case 'current_mode_update':
        _touch();
      case 'notice':
        _onNotice(update);
      case 'session_info_update':
        _touch();
      case 'usage_update':
        _onUsage(update);
      default:
        // Unknown future variants are ignored rather than breaking the turn.
        break;
    }
  }

  void _onUserMessage(Map<String, Object?> update) {
    final content = update['content'];
    if (content is! List) return;
    final text = _contentListText(content);
    if (text.isEmpty) return;
    final messageId = '${update['messageId'] ?? 'user_${_entries.length}'}';
    final existing = _entries.indexWhere(
      (e) =>
          e['type'] == InputRecordedEntry.kindName &&
          e['_acpMessageId'] == messageId,
    );
    if (existing >= 0) {
      final entry = Map<String, Object?>.from(_entries[existing]);
      entry['text'] = text;
      _entries[existing] = entry;
    } else {
      final seq = ++_seq;
      final map = InputRecordedEntry(
        turnId: messageId,
        text: text,
        human: true,
        at: DateTime.now().toUtc().toIso8601String(),
      ).withSeq(seq).toJson();
      map['seq'] = seq;
      map['_acpMessageId'] = messageId;
      _entries.add(map);
    }
    _touch();
  }

  void _onUserChunk(Map<String, Object?> update) {
    final content = update['content'];
    if (content is! Map || content['type'] != 'text') return;
    final text = content['text'];
    if (text is! String || text.isEmpty) return;
    final messageId = '${update['messageId'] ?? 'user_${_entries.length}'}';
    final existing = _entries.indexWhere(
      (e) =>
          e['type'] == InputRecordedEntry.kindName &&
          e['_acpMessageId'] == messageId,
    );
    if (existing >= 0) {
      final entry = Map<String, Object?>.from(_entries[existing]);
      entry['text'] = '${entry['text']}$text';
      _entries[existing] = entry;
    } else {
      final seq = ++_seq;
      final map = InputRecordedEntry(
        turnId: messageId,
        text: text,
        human: true,
        at: DateTime.now().toUtc().toIso8601String(),
      ).withSeq(seq).toJson();
      map['seq'] = seq;
      map['_acpMessageId'] = messageId;
      _entries.add(map);
    }
    _touch();
  }

  void _onAgentMessage(Map<String, Object?> update, {required bool thought}) {
    final content = update['content'];
    final text = content is List ? _contentListText(content) : '';
    final messageId = '${update['messageId'] ?? _assistantMessageId ?? 'msg'}';
    if (_assistantMessageId != null && _assistantMessageId != messageId) {
      _flushAssistantMessage();
    }
    if (thought) {
      if (_assistantText.isNotEmpty && _assistantMessageId != messageId) {
        _flushAssistantMessage();
      }
      _assistantMessageId = messageId;
      _assistantThought = text;
    } else {
      _assistantMessageId = messageId;
      _assistantText = text;
    }
    _rebuildPreview();
    _touch();
  }

  void _onToolContentChunk(Map<String, Object?> update) {
    final id = '${update['toolCallId'] ?? ''}';
    if (id.isEmpty) return;
    final tool = _tools[id];
    if (tool == null) return;
    final content = update['content'];
    final text = _toolContentItemText(content);
    if (text.isNotEmpty) {
      tool.output = _appendText(tool.output, text);
    }
    if (!tool.finished) {
      _setActiveTool(tool);
    }
    _touch();
  }

  void _onAgentChunk(Map<String, Object?> update, {required bool thought}) {
    final content = update['content'];
    if (content is! Map || content['type'] != 'text') return;
    final text = content['text'];
    if (text is! String || text.isEmpty) return;
    final messageId = '${update['messageId'] ?? _assistantMessageId ?? 'msg'}';
    if (_assistantMessageId != null && _assistantMessageId != messageId) {
      _flushAssistantMessage();
    }
    if (thought) {
      if (_assistantText.isNotEmpty && _assistantMessageId != messageId) {
        _flushAssistantMessage();
      }
      _assistantMessageId = messageId;
      _assistantThought += text;
    } else {
      _assistantMessageId = messageId;
      _assistantText += text;
    }
    _rebuildPreview();
    _touch();
  }

  void _rebuildPreview() {
    _preview = [
      if (_assistantThought.isNotEmpty)
        {'kind': 'thinking', 'text': _assistantThought, 'starts_block': true},
      if (_assistantText.isNotEmpty) {'kind': 'text', 'text': _assistantText},
    ];
  }

  void _flushAssistantMessage() {
    if (_assistantText.isEmpty && _assistantThought.isEmpty) {
      _assistantMessageId = null;
      _preview = const [];
      return;
    }
    final message = Message(
      role: Role.assistant,
      content: [if (_assistantText.isNotEmpty) TextBlock(_assistantText)],
      reasoning: [
        if (_assistantThought.isNotEmpty) ReasoningBlock(_assistantThought),
      ],
    );
    _addEntry(
      MessageAppendedEntry(
        turnId: _activeTurn ?? 'acp',
        message: message,
        at: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    _assistantText = '';
    _assistantThought = '';
    _assistantMessageId = null;
    _preview = const [];
    _touch();
  }

  void _onToolCall(Map<String, Object?> update) {
    _flushAssistantMessage();
    final id = '${update['toolCallId'] ?? ''}';
    if (id.isEmpty) return;
    final title = _plainText(
      '${update['title'] ?? update['name'] ?? 'Tool call'}',
    );
    final name = '${update['name'] ?? title}';
    final kind = '${update['kind'] ?? 'other'}';
    final rawInput = update['rawInput'];
    final input = _inputMap(rawInput);
    if (!_tools.containsKey(id)) {
      _addEntry(
        MessageAppendedEntry(
          turnId: _activeTurn ?? 'acp',
          message: Message(
            role: Role.assistant,
            content: [ToolUseBlock(id: id, name: name, input: input)],
          ),
          at: DateTime.now().toUtc().toIso8601String(),
        ),
      );
    }
    final tool = _tools.putIfAbsent(
      id,
      () => _ClientTool(
        id: id,
        title: title,
        name: name,
        kind: kind,
        input: input,
      ),
    );
    tool.title = title;
    tool.status = '${update['status'] ?? tool.status}';
    _setActiveTool(tool);
    _touch();
  }

  void _onToolCallUpdate(Map<String, Object?> update) {
    final id = '${update['toolCallId'] ?? ''}';
    if (id.isEmpty) return;
    final existing = _tools[id];
    if (existing == null) {
      _onToolCall(update);
      final created = _tools[id]!;
      if (update['status'] == 'completed' || update['status'] == 'failed') {
        _finishClientTool(created, update);
      }
      return;
    }
    existing.status = '${update['status'] ?? existing.status}';
    final rawOutput = update['rawOutput'];
    if (rawOutput != null) existing.output = _rawText(rawOutput);
    final content = update['content'];
    if (content is List) {
      final text = _toolContentText(content);
      if (text.isNotEmpty) existing.output = text;
    }
    if (update['title'] is String)
      existing.title = _plainText(update['title'] as String);
    if (existing.status == 'completed' || existing.status == 'failed') {
      _finishClientTool(existing, update);
    } else {
      _setActiveTool(existing);
      _touch();
    }
  }

  void _finishClientTool(_ClientTool tool, Map<String, Object?> update) {
    if (tool.finished) return;
    tool.finished = true;
    _activeTools.remove(tool.id);
    final output = tool.output.isNotEmpty
        ? tool.output
        : _rawText(update['rawOutput']);
    _addEntry(
      MessageAppendedEntry(
        turnId: _activeTurn ?? 'acp',
        message: Message(
          role: Role.user,
          content: [
            ToolResultBlock(
              toolUseId: tool.id,
              content: output,
              isError: tool.status == 'failed',
            ),
          ],
        ),
        at: DateTime.now().toUtc().toIso8601String(),
      ),
    );
    _touch();
  }

  void _setActiveTool(_ClientTool tool) {
    if (tool.finished) return;
    _activeTools[tool.id] = {
      'id': tool.id,
      'name': tool.name,
      'input': tool.input,
      'output': tool.output,
      'output_truncated': false,
      'status': tool.status,
      'progress_history': <String>[],
      'started_at': DateTime.now().toUtc().toIso8601String(),
    };
  }

  void _onPlan(Object? rawEntries, {required bool remove}) {
    if (remove || rawEntries is! List) {
      _planItems = const [];
      _planApproval = 'none';
      _touch();
      return;
    }
    final items = <Map<String, Object?>>[];
    for (final raw in rawEntries) {
      if (raw is! Map) continue;
      final text = raw['content'];
      final status = raw['status'];
      if (text is! String || text.isEmpty) continue;
      items.add({
        'text': text,
        'state': status == 'in_progress' || status == 'completed'
            ? status
            : 'pending',
      });
    }
    _planItems = items;
    _planApproval = 'none';
    _touch();
  }

  void _onCommands(Object? raw) {
    if (raw is! List) return;
    final commands = <SessionCommand>[];
    for (final value in raw) {
      if (value is! Map) continue;
      final type = value['type'];
      if (type != null && type != 'command') continue;
      final name = value['name'];
      if (name is! String || name.isEmpty) continue;
      final description = value['description'];
      commands.add(
        SessionCommand(
          name,
          description is String ? description : '',
          inputPrefix: null,
        ),
      );
    }
    _agentCommands
      ..clear()
      ..addAll(commands);
    _touch();
  }

  void _onConfigOptions(Object? raw) {
    if (raw is! List) return;
    for (final value in raw) {
      if (value is! Map) continue;
      final id = value['configId'] ?? value['id'];
      final category = value['category'];
      final currentValue = value['currentValue'];
      if ((id == 'model' || category == 'model') && currentValue is String) {
        _model = currentValue;
      }
    }
    _touch();
  }

  void _onNotice(Map<String, Object?> update) {
    final title = update['title'];
    final description = update['description'];
    if (title is! String || title.isEmpty) return;
    final text = description is String && description.isNotEmpty
        ? '$title\n$description'
        : title;
    _notices.add(
      SessionNotice.of(seq: _notices.length, afterHistorySeq: _seq, text: text),
    );
    _touch();
  }

  void _onUsage(Map<String, Object?> update) {
    // The token-rate gauge reads session_tokens when present. The ACP used
    // count is a context estimate rather than cumulative spend, so it is
    // only a display hint.
    _touch();
  }

  void _addEntry(SessionEntry entry) {
    final seq = ++_seq;
    final map = entry.withSeq(seq).toJson();
    // SessionEntry.toJson omits seq 0; the TUI's history cursor needs every
    // row's seq, including the first one.
    map['seq'] = seq;
    _entries.add(map);
  }

  Map<String, Object?> _snapshotFeatures() => {
    'tina/chat-tui': {
      'model': _model,
      'session_id': sessionId,
      'token_cap': 0,
      'session_tokens': null,
      'estimated_tokens': 0,
      'show_session_id': true,
      'terminal_alerts_enabled': false,
      'preview_truncated': false,
      'preview': _preview,
    },
    'tina/plans': {'items': _planItems, 'approval': _planApproval ?? 'none'},
  };

  _AcpSnapshot _snapshot() {
    final st = status;
    return _AcpSnapshot(
      cursor: SessionCursor(_epoch, _revision),
      status: st,
      throughSeq: _entries.isEmpty ? -1 : _entries.length - 1,
      throughNoticeSeq: _notices.isEmpty ? -1 : _notices.length - 1,
      requests: [for (final request in _requests.values) request.snapshot],
      activeWork: st.cancellableWork,
      features: _snapshotFeatures(),
      activeTools: {
        for (final entry in _activeTools.entries)
          entry.key: Map<String, Object?>.from(entry.value),
      },
    );
  }

  void _touch() {
    if (_closed) {
      _notifyNow();
      return;
    }
    _revision++;
    if (_pendingNotify) return;
    _pendingNotify = true;
    scheduleMicrotask(() {
      _pendingNotify = false;
      _notifyNow();
    });
  }

  void _notifyNow() {
    final snapshot = _snapshot();
    for (final attachment in _attachments.toList()) {
      attachment._offer(snapshot);
    }
    for (final entry in _statusListeners.entries.toList()) {
      if (!_statusListeners.containsKey(entry.key)) continue;
      try {
        entry.value(status);
      } catch (_) {
        _statusListeners.remove(entry.key);
      }
    }
  }
}

final class _AcpSnapshot implements SessionSnapshot {
  _AcpSnapshot({
    required this.cursor,
    required this.status,
    required this.throughSeq,
    required this.throughNoticeSeq,
    required this.requests,
    required this.activeWork,
    required this.features,
    required this.activeTools,
  });
  @override
  final SessionCursor cursor;
  @override
  final SessionStatus status;
  @override
  final int throughSeq;
  @override
  final int throughNoticeSeq;
  @override
  final List<SessionRequestSnapshot> requests;
  @override
  final List<SessionWork> activeWork;
  @override
  final Map<String, Object?> features;
  @override
  final Map<String, Object?> activeTools;

  @override
  bool get historyPublicationFailed => false;
  @override
  List<Input> get pendingInputs => const [];
  @override
  List<SessionQuestion> get questions => const [];
  @override
  List<String> get plugins => const [
    'tina/chat-tui',
    'tina/plans',
    'tina/status-strip-tui',
    'tina/approvals-stream',
  ];
  @override
  List<String> get unavailableFeatures => const [];
  @override
  List<String> get skippedPlugins => const [];
}

final class _AcpAttachment implements SessionAttachment {
  _AcpAttachment(this._connection, this.initial);
  final AcpClientConnection _connection;
  @override
  final SessionSnapshot initial;
  Completer<SessionUpdate?>? _waiting;
  SessionUpdate? _pending;
  int _lastOffered = -1;
  bool _closed = false;

  @override
  int get bufferedUpdates => _pending == null ? 0 : 1;

  @override
  Future<SessionUpdate?> next() {
    if (_closed) return Future.value(null);
    if (_waiting != null) {
      throw StateError('Only one attachment read at a time');
    }
    final pending = _pending;
    if (pending != null) {
      _pending = null;
      return Future.value(pending);
    }
    final waiter = Completer<SessionUpdate?>();
    _waiting = waiter;
    return waiter.future;
  }

  void _offer(SessionSnapshot snapshot) {
    if (_closed || snapshot.cursor.revision <= _lastOffered) return;
    _lastOffered = snapshot.cursor.revision;
    final waiting = _waiting;
    if (waiting != null && !waiting.isCompleted) {
      _waiting = null;
      waiting.complete(SessionUpdate(snapshot, coalesced: false));
    } else {
      _pending = SessionUpdate(snapshot, coalesced: _pending != null);
    }
  }

  void _complete() {
    if (_closed) return;
    _closed = true;
    _pending = null;
    final waiting = _waiting;
    _waiting = null;
    if (waiting != null && !waiting.isCompleted) waiting.complete(null);
  }

  @override
  SessionHistoryPage history({
    required SessionSnapshot snapshot,
    int afterSeq = -1,
    int limit = 128,
  }) {
    if (_closed) throw StateError('Attachment is closed');
    return _connection.history(
      snapshot: snapshot,
      afterSeq: afterSeq,
      limit: limit,
    );
  }

  @override
  SessionNoticePage notices({
    required SessionSnapshot snapshot,
    int afterSeq = -1,
    int limit = 128,
  }) {
    if (_closed) throw StateError('Attachment is closed');
    return _connection.notices(
      snapshot: snapshot,
      afterSeq: afterSeq,
      limit: limit,
    );
  }

  @override
  void close() {
    if (_closed) return;
    _complete();
    _connection._attachments.remove(this);
  }
}

final class _AcpRequest implements SessionRequest {
  _AcpRequest(this.id, AcpClientConnection connection)
    : _window = connection.requestWindow {
    _snapshot = SessionRequestSnapshot(
      _window.id(id),
      SessionRequestState.accepted,
    );
  }
  final String id;
  final SessionRequestWindow _window;
  late SessionRequestSnapshot _snapshot;
  final _done = Completer<SessionRequestSnapshot>();

  @override
  SessionRequestSnapshot get snapshot => _snapshot;
  @override
  Future<SessionRequestSnapshot> get completed => _done.future;

  void _markRunning() {
    _snapshot = SessionRequestSnapshot(
      _window.id(id),
      SessionRequestState.running,
      inputId: id,
      workId: 'prompt',
    );
  }

  void _reject(String detail) {
    if (_done.isCompleted) return;
    _snapshot = SessionRequestSnapshot(
      _window.id(id),
      SessionRequestState.rejected,
      result: SessionResult(stopReason: StopReason.error, detail: detail),
    );
    _done.complete(_snapshot);
  }

  void _fail(String detail) {
    if (_done.isCompleted) return;
    _snapshot = SessionRequestSnapshot(
      _window.id(id),
      SessionRequestState.failed,
      inputId: id,
      result: SessionResult(stopReason: StopReason.error, detail: detail),
    );
    _done.complete(_snapshot);
  }

  void _finish(SessionRequestState state, SessionResult result) {
    if (_done.isCompleted) return;
    _snapshot = SessionRequestSnapshot(
      _window.id(id),
      state,
      inputId: id,
      result: result,
    );
    _done.complete(_snapshot);
  }
}

final class _AcpQuestionClient implements QuestionClient {
  _AcpQuestionClient(this._connection);
  final AcpClientConnection _connection;
  final _listeners = <Object, void Function(List<SessionQuestion>)>{};

  @override
  bool get canAnswer => !_connection._closed;
  @override
  List<SessionQuestion> get pending => const [];
  @override
  bool answer(String id, String text) => false;
  @override
  bool dismiss(String id) => false;
  @override
  void Function() listen(void Function(List<SessionQuestion>) listener) {
    final key = Object();
    _listeners[key] = listener;
    try {
      listener(const []);
    } catch (_) {
      _listeners.remove(key);
      rethrow;
    }
    return () => _listeners.remove(key);
  }

  @override
  void close() => _listeners.clear();
}

final class _ClientTool {
  _ClientTool({
    required this.id,
    required this.title,
    required this.name,
    required this.kind,
    required this.input,
  });
  final String id;
  String title, name, kind;
  final Map<String, dynamic> input;
  String status = 'pending';
  String output = '';
  bool finished = false;
}

Map<String, dynamic> _inputMap(Object? value) {
  if (value is Map) {
    return {
      for (final entry in value.entries)
        if (entry.key is String) entry.key as String: entry.value,
    };
  }
  if (value == null) return <String, dynamic>{};
  return {'value': value};
}

String _toolContentText(List<dynamic> content) {
  final buffer = StringBuffer();
  void add(String text) {
    if (text.isEmpty) return;
    if (buffer.isNotEmpty) buffer.write('\n');
    buffer.write(text);
  }

  for (final raw in content) {
    final text = _toolContentItemText(raw);
    if (text.isNotEmpty) add(text);
  }
  return buffer.toString();
}

String _toolContentItemText(Object? raw) {
  if (raw is! Map) return '';
  switch (raw['type']) {
    case 'content':
      final inner = raw['content'];
      if (inner is Map && inner['type'] == 'text') {
        return '${inner['text'] ?? ''}';
      }
      return '';
    case 'diff':
      final changes = raw['changes'];
      if (changes is List) {
        final paths = [
          for (final change in changes)
            if (change is Map)
              '${change['operation'] ?? 'modify'} ${change['path'] ?? ''}',
        ];
        return paths.join(', ');
      }
      final path = raw['path'];
      return 'diff: ${path ?? ''}';
    case 'terminal':
      return 'terminal: ${raw['terminalId'] ?? ''}';
    case 'session':
      return 'session: ${raw['sessionId'] ?? ''}';
    default:
      return '';
  }
}

String _contentListText(List<dynamic> content) {
  final buffer = StringBuffer();
  for (final raw in content) {
    if (raw is! Map || raw['type'] != 'text') continue;
    final text = raw['text'];
    if (text is String) buffer.write(text);
  }
  return buffer.toString();
}

String _appendText(String existing, String next) =>
    next.isEmpty ? existing : '$existing$next';

bool _sameRpcId(Object a, Object? b) {
  if (a == b) return true;
  try {
    return jsonEncode(a) == jsonEncode(b);
  } catch (_) {
    return false;
  }
}

String _rawText(Object? value) {
  if (value == null) return '';
  if (value is String) return value;
  try {
    return const JsonEncoder.withIndent('  ').convert(value);
  } catch (_) {
    return '$value';
  }
}

String _plainText(String value) =>
    value.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f]'), ' ');

String _randomHex(int bytes) {
  final random = Random.secure();
  return List.generate(
    bytes,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}
