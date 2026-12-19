/// The JSON-RPC 2.0 transport shared by ACP's agent and client roles.
///
/// ACP over stdio is newline-delimited UTF-8 JSON: every message is one
/// line and stdout carries nothing else. This file owns framing, request
/// correlation in both directions, and JSON-RPC error responses. Protocol
/// version semantics live in the callers.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show stderr;

/// A JSON-RPC error a handler may throw to produce a specific ACP error.
final class AcpError implements Exception {
  const AcpError(this.code, this.message, [this.data]);
  final int code;
  final String message;
  final Object? data;

  @override
  String toString() => 'AcpError($code: $message)';
}

/// The standard ACP/JSON-RPC error codes used by this implementation.
abstract final class AcpErrorCode {
  static const parseError = -32700;
  static const invalidRequest = -32600;
  static const methodNotFound = -32601;
  static const invalidParams = -32602;
  static const internalError = -32603;
  static const requestCancelled = -32800;
  static const resourceNotFound = -32002;
}

/// One bidirectional JSON-RPC connection.
final class AcpConnection {
  AcpConnection({
    required Stream<List<int>> input,
    required Future<void> Function(String line) emit,
    void Function(String message, [Object? error, StackTrace? stack])? log,
  }) : _emit = emit,
       _log = log ?? _defaultLog {
    _subscription = _lines(input).listen(
      _onLine,
      onError: (Object error, StackTrace stack) {
        _log('ACP input error', error, stack);
        _finish(error);
      },
      onDone: () => _finish(),
      cancelOnError: true,
    );
  }

  final Future<void> Function(String line) _emit;
  final void Function(String message, [Object? error, StackTrace? stack]) _log;
  late final StreamSubscription<String> _subscription;

  final _requestHandlers =
      <String, FutureOr<Object?> Function(Object id, Map<String, Object?>)>{};
  final _notificationHandlers =
      <String, FutureOr<void> Function(Map<String, Object?>)>{};
  final _pending = <String, Completer<Object?>>{};
  final _done = Completer<void>();
  Future<void> _writes = Future<void>.value();
  int _nextId = 0;
  bool _closed = false;

  /// Completes when the peer closes the input stream or [close] is called.
  Future<void> get done => _done.future;

  bool get isClosed => _closed;

  /// Handles a request method and returns its result (normally a Map).
  void onRequest(
    String method,
    FutureOr<Object?> Function(Map<String, Object?> params) handler,
  ) {
    _requestHandlers[method] = (_, params) => handler(params);
  }

  /// Handles a request while also receiving its JSON-RPC id. A receiver that
  /// needs to answer `$/cancel_request` for a pending inbound request uses
  /// the id to match it.
  void onRequestWithId(
    String method,
    FutureOr<Object?> Function(Object id, Map<String, Object?> params) handler,
  ) {
    _requestHandlers[method] = handler;
  }

  /// Handles a notification method. Notification failures are logged, never
  /// answered, because JSON-RPC notifications have no response.
  void onNotification(
    String method,
    FutureOr<void> Function(Map<String, Object?> params) handler,
  ) {
    _notificationHandlers[method] = handler;
  }

  /// Sends a request and resolves with its `result`. [onId] exposes the
  /// outbound JSON-RPC id so a caller can later send `$/cancel_request`.
  Future<Object?> sendRequest(
    String method, [
    Map<String, Object?> params = const {},
    void Function(Object id)? onId,
  ]) {
    if (_closed) {
      return Future.error(
        const AcpError(AcpErrorCode.internalError, 'Connection is closed'),
      );
    }
    final id = ++_nextId;
    final completer = Completer<Object?>();
    _pending[_idKey(id)] = completer;
    onId?.call(id);
    _write({'jsonrpc': '2.0', 'id': id, 'method': method, 'params': params});
    return completer.future;
  }

  /// Sends a notification. It is queued behind earlier writes.
  void sendNotification(
    String method, [
    Map<String, Object?> params = const {},
  ]) {
    if (_closed) return;
    _write({'jsonrpc': '2.0', 'method': method, 'params': params});
  }

  /// Sends a response to an inbound request. Used by request handlers only
  /// through [_dispatchRequest].
  void _write(Map<String, Object?> message) {
    if (_closed) return;
    final line = jsonEncode(message);
    _writes = _writes.then((_) => _emit(line)).catchError((
      Object error,
      StackTrace stack,
    ) {
      _log('ACP output error', error, stack);
      _finish(error);
    });
  }

  Future<void> flush() => _writes;

  /// Closes the connection, failing unresolved outbound requests.
  void close([Object? error]) {
    if (_closed) return;
    _closed = true;
    unawaited(_subscription.cancel());
    final failure =
        error ??
        const AcpError(AcpErrorCode.internalError, 'Connection closed');
    for (final waiter in _pending.values.toList()) {
      if (!waiter.isCompleted) waiter.completeError(failure);
    }
    _pending.clear();
    if (!_done.isCompleted) _done.complete();
  }

  void _finish([Object? error]) {
    if (_closed) return;
    _closed = true;
    final failure =
        error ??
        const AcpError(AcpErrorCode.internalError, 'Connection closed');
    for (final waiter in _pending.values.toList()) {
      if (!waiter.isCompleted) waiter.completeError(failure);
    }
    _pending.clear();
    if (!_done.isCompleted) _done.complete();
  }

  void _onLine(String line) {
    if (_closed) return;
    if (line.trim().isEmpty) return;
    Object? decoded;
    try {
      decoded = jsonDecode(line);
    } on FormatException catch (error) {
      _write({
        'jsonrpc': '2.0',
        'id': null,
        'error': {
          'code': AcpErrorCode.parseError,
          'message': 'Parse error: ${error.message}',
        },
      });
      return;
    }
    if (decoded is! Map) {
      _write({
        'jsonrpc': '2.0',
        'id': null,
        'error': {
          'code': AcpErrorCode.invalidRequest,
          'message': 'Invalid JSON-RPC message',
        },
      });
      return;
    }
    final message = Map<String, Object?>.from(decoded);
    if (message['jsonrpc'] != '2.0') {
      _respondInvalid(message['id'], 'Invalid JSON-RPC version');
      return;
    }
    if (message.containsKey('method')) {
      final method = message['method'];
      if (method is! String || method.isEmpty) {
        _respondInvalid(message['id'], 'method must be a non-empty string');
        return;
      }
      final rawParams = message['params'];
      if (rawParams != null && rawParams is! Map) {
        _respondInvalid(message['id'], 'params must be an object');
        return;
      }
      final params = rawParams == null
          ? <String, Object?>{}
          : Map<String, Object?>.from(rawParams as Map);
      if (message.containsKey('id')) {
        final id = message['id'];
        if (id == null) {
          _write({
            'jsonrpc': '2.0',
            'id': null,
            'error': {
              'code': AcpErrorCode.invalidRequest,
              'message': 'Request id must not be null',
            },
          });
          return;
        }
        unawaited(_dispatchRequest(id, method, params));
      } else {
        unawaited(_dispatchNotification(method, params));
      }
      return;
    }
    if (message.containsKey('id')) {
      final key = _idKey(message['id']);
      final waiter = _pending.remove(key);
      if (waiter == null || waiter.isCompleted) return;
      final error = message['error'];
      if (error is Map) {
        waiter.completeError(
          AcpError(
            (error['code'] as num?)?.toInt() ?? AcpErrorCode.internalError,
            '${error['message'] ?? 'Request failed'}',
            error['data'],
          ),
        );
      } else {
        waiter.complete(message['result']);
      }
      return;
    }
    _log('ACP: ignoring invalid message ${message.keys.toList()}');
  }

  void _respondInvalid(Object? id, String message) {
    _write({
      'jsonrpc': '2.0',
      'id': id is int || id is String ? id : null,
      'error': {'code': AcpErrorCode.invalidRequest, 'message': message},
    });
  }

  Future<void> _dispatchRequest(
    Object id,
    String method,
    Map<String, Object?> params,
  ) async {
    final handler = _requestHandlers[method];
    if (handler == null) {
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'error': {
          'code': AcpErrorCode.methodNotFound,
          'message': 'Method not found: $method',
        },
      });
      return;
    }
    try {
      final result = await Future.sync(() => handler(id, params));
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'result': result ?? <String, Object?>{},
      });
    } on AcpError catch (error) {
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'error': {
          'code': error.code,
          'message': error.message,
          if (error.data != null) 'data': error.data,
        },
      });
    } catch (error, stack) {
      _log('ACP handler failed: $method', error, stack);
      _write({
        'jsonrpc': '2.0',
        'id': id,
        'error': {
          'code': AcpErrorCode.internalError,
          'message': 'Internal error',
        },
      });
    }
  }

  Future<void> _dispatchNotification(
    String method,
    Map<String, Object?> params,
  ) async {
    final handler = _notificationHandlers[method];
    if (handler == null) return;
    try {
      await Future.sync(() => handler(params));
    } catch (error, stack) {
      _log('ACP notification failed: $method', error, stack);
    }
  }

  static String _idKey(Object? id) => jsonEncode(id);

  static void _defaultLog(String message, [Object? error, StackTrace? stack]) {
    // stderr is the ACP logging stream. stdout is protocol only.
    stderr.writeln('$message${error == null ? '' : ': $error'}');
  }
}

/// Splits a byte stream into newline-delimited UTF-8 strings. A line feed
/// cannot occur inside a multi-byte UTF-8 sequence, so decoding complete
/// lines never splits a character at a transport chunk boundary.
Stream<String> _lines(Stream<List<int>> source) async* {
  var carry = <int>[];
  await for (final chunk in source) {
    carry.addAll(chunk);
    var start = 0;
    for (var i = 0; i < carry.length; i++) {
      if (carry[i] != 0x0a) continue;
      var end = i;
      if (end > start && carry[end - 1] == 0x0d) end--;
      yield utf8.decode(carry.sublist(start, end));
      start = i + 1;
    }
    if (start > 0) carry = carry.sublist(start);
  }
  if (carry.isNotEmpty) {
    var end = carry.length;
    if (end > 0 && carry[end - 1] == 0x0d) end--;
    yield utf8.decode(carry.sublist(0, end));
  }
}
