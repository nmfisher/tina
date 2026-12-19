/// A fake DevTools server: the real CDP wire surface over dart:io — the
/// `/json/list` and `/json/version` HTTP discovery endpoints (GUID-shaped
/// WebSocket URLs, as Chrome emits), a page WebSocket and a browser
/// WebSocket (`/devtools/page/<GUID>`, `/devtools/browser/<GUID>`),
/// recorded calls, scripted results and events. No browser is ever
/// spawned. Payloads a test supplies must follow Chrome's real schema —
/// `backendDOMNodeId`, `DOM.getBoxModel`'s `model.content`,
/// `AXNode.properties` with JSON-boolean values, `RootWebArea` roots,
/// `Page.getNavigationHistory` titles, `Page.navigate` `errorText` —
/// because the tests are only meaningful if the fake speaks the same wire
/// format real Chrome does.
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
  var _started = false;

  /// The loopback port the fake answers on.
  int get port => _port;

  /// The URL base the fake launcher hands the plugin's transport.
  String get httpBase => 'http://127.0.0.1:$_port';

  Future<void> start() async {
    if (_started) return; // idempotent: a launcher may call it twice.
    _started = true;
    final server = await HttpServer.bind('127.0.0.1', 0);
    _http = server;
    _port = server.port;
    server.listen((request) async {
      if (request.uri.path == '/json/list') {
        final body = jsonEncode([
          {
            'description': '',
            'id': 'FAKEPAGE-1111111-2222-3333-4444-555555555555',
            'title': title,
            'type': 'page',
            'url': 'about:blank',
            'webSocketDebuggerUrl':
                'ws://127.0.0.1:$_port/devtools/page/FAKEPAGE-1111111-2222-3333-4444-555555555555',
          },
        ]);
        request.response.headers.contentType = ContentType.json;
        request.response.write(body);
        await request.response.close();
        return;
      }
      if (request.uri.path == '/json/version') {
        final body = jsonEncode({
          'Browser': 'FakeChrome/1.0',
          'Protocol-Version': '1.3',
          'User-Agent': 'Fake Chrome',
          'webSocketDebuggerUrl':
              'ws://127.0.0.1:$_port/devtools/browser/FAKEBROWSER-1111111-2222-3333-4444-555555555555',
        });
        request.response.headers.contentType = ContentType.json;
        request.response.write(body);
        await request.response.close();
        return;
      }
      if (request.uri.path ==
          '/devtools/page/FAKEPAGE-1111111-2222-3333-4444-555555555555') {
        final socket = await WebSocketTransformer.upgrade(request);
        _page = socket;
        _serve(socket);
        return;
      }
      // The browser-level socket: `/devtools/browser/<GUID>` is the only
      // path Chrome accepts Browser.* calls on.
      if (request.uri.path.startsWith('/devtools/browser/')) {
        final socket = await WebSocketTransformer.upgrade(request);
        _serve(socket);
        return;
      }
      request.response.statusCode = 404;
      await request.response.close();
    });
  }

  /// The shared call loop: record the call, answer with the scripted
  /// result (or an error envelope on [CdpFailure]).
  void _serve(WebSocket socket) {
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
      // A navigation check may outlive the test's page.
      if (socket.readyState == WebSocket.open) {
        socket.add(jsonEncode({'id': id, 'result': result ?? {}}));
      }
    });
  }

  /// Pushes a browser-initiated event to the connected page socket.
  void emit(String method, [Map<String, Object?> params = const {}]) {
    _page?.add(jsonEncode({'method': method, 'params': params}));
  }

  /// Closes the page WebSocket server-side, as a crashed tab would. The
  /// plugin must detect the dead connection and relaunch on the next call.
  Future<void> killPageSocket() async {
    await _page?.close();
    _page = null;
  }

  Future<void> close() async {
    await _page?.close();
    await _http?.close(force: true);
    _started = false;
  }

  bool called(String method) => calls.any((call) => call.method == method);

  RecordedCall? lastCall(String method) {
    for (final call in calls.reversed) {
      if (call.method == method) return call;
    }
    return null;
  }
}

/// The last `Input.dispatchKeyEvent` of [phase] ('keyDown'/'keyUp') —
/// keyUp calls follow keyDown calls, so plain lastCall() sees only the
/// keyUp.
RecordedCall? lastKeyCall(FakeDevTools fake, String phase) {
  for (final call in fake.calls.reversed) {
    if (call.method == 'Input.dispatchKeyEvent' &&
        call.params['type'] == phase) {
      return call;
    }
  }
  return null;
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
