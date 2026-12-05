/// The CDP transport: headless Chrome discovery, the DevTools HTTP
/// endpoints, and the JSON-over-WebSocket connection — all on dart:io.
///
/// The transport never speaks page semantics; that is
/// [BrowserController]'s job. Everything is behind seams so tests drive a
/// fake DevTools server ([ChromeLauncher]) instead of spawning a browser:
/// the launcher produces a [LaunchedBrowser] with the HTTP base the
/// `/json` endpoints answer on and, when Chrome announced one, the
/// browser-level WebSocket URL (`/devtools/browser/<GUID>` — Chrome
/// refuses the bare path).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'json_refs.dart';

/// How to obtain a browser. The real launcher spawns Chrome and parses the
/// discovery line off stderr; tests hand back a fake DevTools server.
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
    this.browserWsUrl,
  });

  /// `http://127.0.0.1:<port>` — the DevTools HTTP endpoints
  /// (`/json/list`, `/json/version`).
  final String httpBase;

  /// The browser-level WebSocket URL Chrome announced on the discovery
  /// line (`ws://127.0.0.1:<port>/devtools/browser/<GUID>`). Null when the
  /// launcher could not parse one; shutdown then probes `/json/version`.
  final String? browserWsUrl;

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

  /// Whether the socket is gone (closed by either side, or errored). Calls
  /// on a closed connection fail immediately.
  bool get isClosed => _closed;

  /// Every browser-initiated CDP event. Broadcast: listeners attached after
  /// an event flew by do not see it.
  Stream<Map<String, Object?>> get events => _events.stream;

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
    // CDP frames are JSON text, but a broken peer can hand over anything:
    // one malformed frame must not kill the reader loop.
    final message = jsonMap(switch (data) {
      final String text => jsonDecodeOr(text),
      final List<int> bytes =>
        jsonDecodeOr(utf8.decode(bytes, allowMalformed: true)),
      _ => null,
    });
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

/// Decodes JSON, degrading to null on anything that is not JSON instead of
/// throwing out of the socket listener.
Object? jsonDecodeOr(String text) {
  try {
    return jsonDecode(text);
  } on FormatException {
    return null;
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

  Future<String> _getJson(String path) async {
    final request = await _client.getUrl(Uri.parse('$httpBase$path'));
    final response = await request.close();
    return response.transform(utf8.decoder).join();
  }

  /// The page targets the browser hosts. The plugin drives the first
  /// `type: page` target — the tab headless Chrome opens with.
  Future<List<Map<String, Object?>>> listTargets() async {
    final targets = jsonList(jsonDecode(await _getJson('/json/list')));
    return [
      for (final target in targets ?? const [])
        if (jsonMap(target) != null) jsonMap(target)!,
    ];
  }

  /// The browser-level WebSocket URL from `/json/version` — the GUID path
  /// Chrome insists on for `Browser.close`.
  Future<String> browserWsUrl() async {
    final version = jsonMap(jsonDecode(await _getJson('/json/version')));
    return jsonString(version?['webSocketDebuggerUrl']);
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
  // Chrome writes nothing useful to stdout, but an unread pipe can wedge
  // the child once its buffer fills — drain it.
  unawaited(process.stdout.drain<void>().catchError((Object _) {}));
  // Waits for the discovery line; the stderr subscription keeps draining
  // to the very end so post-discovery output can never block the browser.
  final discovery = _discoverDevTools(process.stderr).timeout(
    const Duration(seconds: 20),
    onTimeout: () {
      process.kill(ProcessSignal.sigterm);
      throw const BrowserUnavailableException(
          'browser did not report a DevTools endpoint within 20s');
    },
  );
  ({int port, String? browserWsUrl}) found;
  try {
    found = await discovery;
  } on Object {
    // Chrome died (or never announced a port): the profile would leak
    // because shutdown() below is never installed — clean it up here.
    try {
      await profile.delete(recursive: true);
    } catch (_) {}
    rethrow;
  }
  final port = found.port;

  Future<void> shutdown() async {
    // Graceful first: CDP's Browser.close lets the browser flush its
    // profile. It MUST ride the GUID browser socket Chrome announced —
    // the bare /devtools/browser path 404s. Without the announced URL,
    // probe /json/version, which carries the same GUID URL.
    var graceful = false;
    final wsUrl = found.browserWsUrl;
    try {
      final url = (wsUrl == null || wsUrl.isEmpty)
          ? await _browserWsUrlFromVersion(port)
          : wsUrl;
      if (url.isNotEmpty) {
        final connection = await CdpConnection.connect(url);
        await connection.call(
            'Browser.close', const {}, const Duration(seconds: 2));
        await connection.close();
        graceful = true;
      }
    } catch (_) {
      graceful = false;
    }
    if (!graceful) {
      // Signal only the process this launcher started — never an
      // unrelated pid.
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
    httpBase: 'http://127.0.0.1:$port',
    shutdown: shutdown,
    browserWsUrl: found.browserWsUrl,
  );
}

/// Chrome's announcement: `DevTools listening on
/// ws://127.0.0.1:<port>/devtools/browser/<GUID>`.
final RegExp _discoveryLine =
    RegExp(r'DevTools listening on (ws://[^:\s]+:(\d+)/\S+)');

/// Reads stderr until Chrome announces its endpoint. Returns the port and
/// the announced browser WebSocket URL; errors when stderr closes first
/// (the browser exited before becoming debuggable). The underlying
/// subscription is never cancelled: stderr keeps draining after the port
/// arrives.
Future<({int port, String? browserWsUrl})> _discoverDevTools(
    Stream<List<int>> stderr) {
  final done = Completer<({int port, String? browserWsUrl})>();
  // Chunk boundaries can split multi-byte characters mid-way; decoding the
  // whole stream as UTF-8 through LineSplitter is the only safe split.
  stderr.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
    if (done.isCompleted) return;
    final match = _discoveryLine.firstMatch(line);
    if (match == null) return;
    done.complete((
      port: int.parse(match.group(2)!),
      browserWsUrl: match.group(1),
    ));
  }, onDone: () {
    if (!done.isCompleted) {
      done.completeError(const BrowserUnavailableException(
          'the browser exited before reporting a DevTools endpoint'));
    }
  }, onError: (Object error) {
    if (!done.isCompleted) done.completeError(error);
  });
  return done.future;
}

/// `/json/version`'s `webSocketDebuggerUrl`, or the empty string when the
/// browser no longer answers (it may already be gone).
Future<String> _browserWsUrlFromVersion(int port) async {
  final client = HttpClient();
  try {
    final request =
        await client.getUrl(Uri.parse('http://127.0.0.1:$port/json/version'));
    final response = await request.close();
    final body = await response.transform(utf8.decoder).join();
    final version = jsonMap(jsonDecode(body));
    return jsonString(version?['webSocketDebuggerUrl']);
  } catch (_) {
    return '';
  } finally {
    client.close();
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
/// the well-known names on PATH, then the macOS app bundles (macos-arm64
/// has no Chromium packages on PATH). Null when nothing is there.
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
  if (Platform.isMacOS) {
    const bundles = [
      '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome',
      '/Applications/Chromium.app/Contents/MacOS/Chromium',
    ];
    for (final candidate in bundles) {
      if (File(candidate).existsSync()) return candidate;
    }
  }
  return null;
}
