/// A fake DevTools server: enough CDP over dart:io to drive the plugin's
/// whole surface in tests — the `/json/list` HTTP discovery endpoint, one
/// page WebSocket, recorded calls, scripted results and events. No browser
/// is ever spawned.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:tina_browser/tina_browser.dart';

/// One recorded CDP call: method name and the params the caller sent.
final class RecordedCall {
  RecordedCall(this.method, this.params);
  final String method;
  final Map<String, Object?> params;
  @override
  String toString() => '$method $params';
}

Map<String, Object?>? _jsonMap(Object? value) =>
    value is Map<String, Object?> ? value : null;

/// The fake. [handler] answers a call with its `result` payload (or throws
/// a [CdpFailure] to raise the error envelope); [emit] lets a test push
/// browser-initiated events like `Page.loadEventFired`.
final class FakeDevTools {
  FakeDevTools({this.handler, this.title = 'Fake page'});

  Future<Object?> Function(String method, Map<String, Object?> params)? handler;
  final String title;

  final calls = <RecordedCall>[];
  HttpServer? _http;
  WebSocket? _page;
  var _port = 0;

  /// The URL base the fake launcher hands the plugin's transport.
  String get httpBase => 'http://127.0.0.1:$_port';

  Future<void> start() async {
    final server = await HttpServer.bind('127.0.0.1', 0);
    _http = server;
    _port = server.port;
    server.listen((request) async {
      if (request.uri.path == '/json/list') {
        final body = jsonEncode([
          {
            'id': 'page-1',
            'type': 'page',
            'title': title,
            'url': 'about:blank',
            'webSocketDebuggerUrl': 'ws://127.0.0.1:$_port/devtools/page/1',
          },
        ]);
        request.response.headers.contentType = ContentType.json;
        request.response.write(body);
        await request.response.close();
        return;
      }
      if (request.uri.path == '/devtools/page/1') {
        final socket = await WebSocketTransformer.upgrade(request);
        _page = socket;
        socket.listen((data) async {
          final message = _jsonMap(data is String ? jsonDecode(data) : null);
          if (message == null) return;
          final id = message['id'];
          final method = message['method'];
          final params = _jsonMap(message['params']) ?? <String, Object?>{};
          if (id is! int || method is! String) return;
          calls.add(RecordedCall(method, params));
          Object? result;
          try {
            result = await handler?.call(method, params);
          } on CdpFailure catch (failure) {
            socket.add(jsonEncode({
              'id': id,
              'error': {'message': failure.message},
            }));
            return;
          }
          socket.add(jsonEncode({'id': id, 'result': result ?? {}}));
        });
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
  }

  /// Pushes a browser-initiated event to the connected page socket.
  void emit(String method, [Map<String, Object?> params = const {}]) {
    _page?.add(jsonEncode({'method': method, 'params': params}));
  }

  Future<void> close() async {
    await _page?.close();
    await _http?.close(force: true);
  }

  bool called(String method) => calls.any((call) => call.method == method);

  RecordedCall? lastCall(String method) {
    for (final call in calls.reversed) {
      if (call.method == method) return call;
    }
    return null;
  }
}

/// A scripted CDP error envelope.
final class CdpFailure implements Exception {
  const CdpFailure(this.message);
  final String message;
}

/// The [ChromeLauncher] backed by a [FakeDevTools] — the seam that keeps
/// every plugin test off real Chrome.
ChromeLauncher fakeLauncher(FakeDevTools fake) =>
    (BrowserLaunchOptions options) async {
      await fake.start();
      return LaunchedBrowser(httpBase: fake.httpBase, shutdown: fake.close);
    };
