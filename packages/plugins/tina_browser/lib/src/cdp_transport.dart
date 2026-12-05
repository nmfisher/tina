/// The CDP transport: headless Chrome discovery, the DevTools HTTP
/// endpoints, and the JSON-over-WebSocket connection — all on dart:io.
///
/// The transport never speaks page semantics; that is
/// [BrowserController]'s job. Everything is behind seams so tests drive a
/// fake DevTools server ([ChromeLauncher]) instead of spawning a browser:
/// the launcher produces a [LaunchedBrowser] with the HTTP base the
/// `</json` endpoints answer on and the browser-level WebSocket URL.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'json_refs.dart';

/// How to obtain a browser. The real launcher spawns Chrome and parses the
/// discovery port off stderr; tests hand back a fake DevTools server.
typedef ChromeLauncher = Future<LaunchedBrowser> Function(
    BrowserLaunchOptions options);

/// Launch parameters. [binaryPath] overrides the PATH lookup when set.
final class BrowserLaunchOptions {
  const BrowserLaunchOptions({required this.headless, this.binaryPath});
  final bool headless;
  final String? binaryPath;
}

/// A running browser the plugin owns.
final class LaunchedBrowser {
  LaunchedBrowser({
    required this.httpBase,
    required this.shutdown,
  });

  /// `http://127.0.0.1:<port>` — the DevTools HTTP endpoints
  /// (`/json/list`, `/json/version`).
  final String httpBase;

  /// Stops the browser. Implementations only ever touch the process they
  /// launched themselves.
  final Future<void> Function() shutdown;
}

/// The CDP WebSocket connection: id-matched request futures plus a broadcast
/// stream of events (used to await `Page.loadEventFired`).
final class CdpConnection {
  CdpConnection._(this._socket) {
    _socket.listen(_onData, onDone: _onDone, onError: _onError);
  }

  final WebSocket _socket;
  final _pending = <int, Completer<Object?>>{};
  final _events = StreamController<Map<String, Object?>>.broadcast();

  var _nextId = 1;
  var _closed = false;

  static Future<CdpConnection> connect(String url) async {
    final socket = await WebSocket.connect(url);
    return CdpConnection._(socket);
  }

  /// Calls a CDP method and completes with its `result` payload. Errors
  /// (the `{id, error}` envelope) and socket loss complete with an
  /// exception the controller turns into a tool error.
  Future<Object?> call(
    String method, [
    Map<String, Object?> params = const {},
    Duration timeout = const Duration(seconds: 15),
  ]) {
    if (_closed) {
      return Future.error(StateError('CDP connection is closed'));
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    _socket.add(jsonEncode({'id': id, 'method': method, 'params': params}));
    return completer.future.timeout(timeout, onTimeout: () {
      _pending.remove(id);
      throw TimeoutException('CDP call $method timed out', timeout);
    });
  }

  /// The next event with [method]'s name, or a timeout error.
  Future<Map<String, Object?>> waitEvent(
    String method,
    Duration timeout,
  ) {
    return _events.stream
        .firstWhere(
          (event) => event['method'] == method,
          orElse: () => throw TimeoutException(
              'CDP event $method never arrived', timeout),
        )
        .timeout(timeout)
        .then((event) => event);
  }

  void _onData(dynamic data) {
    final message = jsonMap(jsonDecode(data is String ? data : ''));
    if (message == null) return;
    final id = message['id'];
    if (id is int) {
      final completer = _pending.remove(id);
      if (completer == null) return;
      if (jsonMap(message['error']) != null) {
        completer.completeError(CdpError(jsonString(
            jsonMap(message['error'])?['message'], 'CDP call failed')));
      } else {
        completer.complete(message['result']);
      }
      return;
    }
    if (message['method'] is String) _events.add(message);
  }

  void _onDone() {
    _closed = true;
    for (final completer in _pending.values) {
      completer.completeError(StateError('CDP connection closed'));
    }
    _pending.clear();
    _events.close();
  }

  void _onError(Object error) => _onDone();

  Future<void> close() async {
    _closed = true;
    await _socket.close();
    _onDone();
  }
}

/// A CDP call the browser answered with an error envelope.
final class CdpError implements Exception {
  CdpError(this.message);
  final String message;
  @override
  String toString() => message;
}

/// The DevTools HTTP half: target discovery and the version probe.
final class DevToolsHttp {
  DevToolsHttp(this._client, this.httpBase);

  final HttpClient _client;
  final String httpBase;

  /// The page targets the browser hosts. The plugin drives the first
  /// `type: page` target — the tab headless Chrome opens with.
  Future<List<Map<String, Object?>>> listTargets() async {
    final request = await _client.getUrl(Uri.parse('$httpBase/json/list'));
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    final targets = jsonList(jsonDecode(body));
    return [
      for (final target in targets ?? const [])
        if (jsonMap(target) != null) jsonMap(target)!,
    ];
  }

  void close() => _client.close();
}

/// The default [ChromeLauncher]: spawns the browser binary with a throwaway
/// profile and a debugging port picked by Chrome itself, then reads the
/// discovery line off stderr. Only ever touches the child it started.
Future<LaunchedBrowser> launchChrome(BrowserLaunchOptions options) async {
  final binary = resolveBrowserBinary(options.binaryPath);
  if (binary == null) {
    throw const BrowserUnavailableException(
        'no Chrome or Chromium binary found (set tina/browser/binary_path)');
  }
  final profile = await Directory.systemTemp.createTemp('tina_browser_');
  final args = [
    if (options.headless) '--headless',
    '--remote-debugging-port=0',
    '--user-data-dir=${profile.path}',
    '--no-first-run',
    '--no-default-browser-check',
    '--disable-gpu',
    'about:blank',
  ];
  final process = await Process.start(binary, args);
  final port = await _discoveryPort(process.stderr).timeout(
    const Duration(seconds: 20),
    onTimeout: (sink) {
      process.kill(ProcessSignal.sigterm);
      sink.addError(const BrowserUnavailableException(
          'browser did not report a DevTools endpoint'));
    },
  );
  Future<void> shutdown() async {
    // Graceful first: CDP's Browser.close lets the browser flush its
    // profile. If that is unavailable, signal only the process this
    // launcher started — never an unrelated pid.
    try {
      final connection =
          await CdpConnection.connect('ws://127.0.0.1:$port/devtools/browser');
      await connection.call(
          'Browser.close', const {}, const Duration(seconds: 2));
      await connection.close();
    } catch (_) {
      process.kill(ProcessSignal.sigterm);
    }
    // Reap within a grace window; a browser that ignores the graceful path
    // is killed — still only this child.
    try {
      await process.exitCode.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      process.kill(ProcessSignal.sigkill);
      await process.exitCode;
    }
    try {
      await profile.delete(recursive: true);
    } catch (_) {}
  }

  return LaunchedBrowser(
      httpBase: 'http://127.0.0.1:$port', shutdown: shutdown);
}

/// Reads stderr until Chrome announces its endpoint; returns the port.
Stream<int> _discoveryPort(Stream<List<int>> stderr) async* {
  await for (final chunk in stderr) {
    for (final line in utf8.decode(chunk).split('\n')) {
      final match =
          RegExp(r'DevTools listening on ws://[^:/]+:(\d+)/').firstMatch(line);
      if (match != null) {
        yield int.parse(match.group(1)!);
        return;
      }
    }
  }
}

/// The error the plugin turns into "publishes unavailable".
final class BrowserUnavailableException implements Exception {
  const BrowserUnavailableException(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Finds a usable browser binary: an explicit override when set, otherwise
/// the well-known names scanned across PATH. Null when nothing is there.
String? resolveBrowserBinary(String? override) {
  if (override != null && override.trim().isNotEmpty) {
    final candidate = override.trim();
    if (File(candidate).existsSync()) return candidate;
    return null;
  }
  const names = [
    'google-chrome',
    'google-chrome-stable',
    'chromium',
    'chromium-browser',
  ];
  final path = Platform.environment['PATH'] ?? '';
  for (final dir in path.split(':')) {
    for (final name in names) {
      final candidate = '$dir/$name';
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}
