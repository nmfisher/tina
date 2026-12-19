/// `tina acp client -- <agent-command>`: Tina's TUI as an ACP client/editor
/// driving an external ACP agent.
library;

import 'dart:async';
import 'dart:io';

import 'package:tina_console/tina_console.dart' show ConsoleWorkspace;
import 'package:tina_host/tina_host.dart';
import 'package:tina_tui/tina_tui.dart' show SessionView;

import '../session_terminal.dart' show SessionTerminal;
import '../tui_app.dart' show runTui;
import '../tui_session.dart' show TuiSessionHandle;
import 'acp_client_connection.dart';
import 'acp_client_ui.dart';
import 'acp_jsonrpc.dart';

const acpClientUsage = '''
usage: tina acp client [--cwd DIR] [--backend auto|ansi|notcurses] -- <command> [args...]
       tina acp client [--cwd DIR] <command> [args...]

Runs Tina's TUI against an external ACP v1/v2 agent over stdio. Tina provides
the editor UI and answers session/request_permission; the external agent
owns the model loop and conversation. Client-side fs/terminal capabilities
are not advertised, so the agent executes its own tools.
''';

/// Runs `tina acp client ...`; returns null when the arguments are not the
/// ACP client subcommand.
Future<int?> runAcpClientSubcommand(
  List<String> args, {
  required String version,
}) async {
  if (args.length < 2 || args[0] != 'acp' || args[1] != 'client') return null;
  final rest = args.skip(2).toList();
  String cwd = Directory.current.path;
  String backend = 'auto';
  final command = <String>[];
  var i = 0;
  for (; i < rest.length; i++) {
    final arg = rest[i];
    if (arg == '--') {
      command.addAll(rest.skip(i + 1));
      break;
    }
    if (arg == '--help' || arg == '-h') {
      stdout.writeln(acpClientUsage);
      return 0;
    }
    if (arg == '--cwd') {
      if (++i >= rest.length) {
        stderr.writeln('tina acp client: --cwd needs a directory');
        return 64;
      }
      cwd = rest[i];
      continue;
    }
    if (arg.startsWith('--cwd=')) {
      cwd = arg.substring('--cwd='.length);
      continue;
    }
    if (arg == '--backend') {
      if (++i >= rest.length) {
        stderr.writeln('tina acp client: --backend needs a value');
        return 64;
      }
      backend = rest[i];
      continue;
    }
    if (arg.startsWith('--backend=')) {
      backend = arg.substring('--backend='.length);
      continue;
    }
    if (arg.startsWith('--')) {
      stderr.writeln('tina acp client: unknown option $arg');
      stderr.writeln(acpClientUsage);
      return 64;
    }
    command.addAll(rest.skip(i));
    break;
  }
  if (command.isEmpty) {
    stderr.writeln('tina acp client: an agent command is required');
    stderr.writeln(acpClientUsage);
    return 64;
  }
  final absoluteCwd = Directory(cwd).absolute.path;
  if (!Directory(absoluteCwd).existsSync()) {
    stderr.writeln('tina acp client: cwd does not exist: $absoluteCwd');
    return 66;
  }
  AcpClientSession? client;
  try {
    client = await AcpClientSession.start(
      command: command,
      cwd: absoluteCwd,
      version: version,
    );
    final session = AcpRemoteTuiSession(client);
    return await runTui(session, backend: backend);
  } on Object catch (error) {
    final tail = client?.stderrTail() ?? '';
    stderr.writeln('tina acp client: $error');
    if (tail.isNotEmpty) {
      stderr.writeln('agent stderr:\n$tail');
    }
    await client?.shutdown();
    return 66;
  }
}

/// One spawned external agent plus the client connection to it.
final class AcpClientSession {
  AcpClientSession._(
    this.process,
    this.rpc,
    this.connection, {
    required this.stderrTail,
    required StreamSubscription<String> stderrSub,
  }) : _stderrSub = stderrSub;
  final Process process;
  final AcpConnection rpc;
  final AcpClientConnection connection;
  final String Function() stderrTail;
  final StreamSubscription<String> _stderrSub;
  bool _closed = false;

  static Future<AcpClientSession> start({
    required List<String> command,
    required String cwd,
    required String version,
  }) async {
    final process = await Process.start(
      command.first,
      command.skip(1).toList(),
      workingDirectory: cwd,
      runInShell: false,
    );
    final stderrBuffer = _BoundedText(16 * 1024);
    final stderrSub = process.stderr
        .transform(const SystemEncoding().decoder)
        .listen(stderrBuffer.add, onError: (_) {});
    final rpc = AcpConnection(
      input: process.stdout,
      emit: (line) async {
        process.stdin.writeln(line);
        await process.stdin.flush();
      },
      log: (message, [error, stack]) {
        stderr.writeln(
          'tina acp client: $message${error == null ? '' : ': $error'}',
        );
      },
    );
    var exited = false;
    var exitCode = -1;
    unawaited(
      process.exitCode.then((code) {
        exited = true;
        exitCode = code;
      }),
    );
    try {
      final info = {'name': 'tina', 'title': 'Tina', 'version': version};
      final initialize = await rpc
          .sendRequest('initialize', {
            // Advertise the newest version we speak. The v1 fields stay
            // present so a v1-only agent can select v1 on the same request;
            // v2 agents ignore them under their selected version.
            'protocolVersion': 2,
            'capabilities': <String, Object?>{},
            'info': info,
            'clientCapabilities': <String, Object?>{},
            'clientInfo': info,
          })
          .timeout(const Duration(seconds: 30));
      if (initialize is! Map) {
        throw StateError('Agent returned a malformed initialize response');
      }
      final negotiated = initialize['protocolVersion'];
      if (negotiated != 1 && negotiated != 2) {
        throw StateError(
          'Agent selected unsupported ACP protocol version $negotiated',
        );
      }
      final session = await rpc
          .sendRequest('session/new', {'cwd': cwd, 'mcpServers': <Object?>[]})
          .timeout(const Duration(seconds: 30));
      if (session is! Map || session['sessionId'] is! String) {
        throw StateError('Agent returned no sessionId from session/new');
      }
      final agentInfo = initialize['info'] ?? initialize['agentInfo'];
      final agent = agentInfo is Map ? agentInfo : const {};
      final connection = AcpClientConnection(
        rpc: rpc,
        sessionId: session['sessionId'] as String,
        cwd: cwd,
        agentName: '${agent['name'] ?? 'acp-agent'}',
        agentVersion: '${agent['version'] ?? ''}',
        protocolVersion: negotiated as int,
      );
      // Feed config/commands carried by the setup response itself.
      if (session['configOptions'] is List) {
        connection.applyConfigOptions(session['configOptions']);
      }
      if (session['availableCommands'] is List) {
        connection.applyAvailableCommands(session['availableCommands']);
      }
      unawaited(
        process.exitCode.then((code) {
          if (connection.isClosed) return;
          connection.addAgentNotice(
            'ACP agent exited${code == 0 ? '' : ' with code $code'}.',
          );
          connection.close();
        }),
      );
      unawaited(
        rpc.done.then((_) {
          if (!connection.isClosed) connection.close();
        }),
      );
      final client = AcpClientSession._(
        process,
        rpc,
        connection,
        stderrTail: () {
          if (!exited) return stderrBuffer.text;
          return '${stderrBuffer.text}${exitCode == 0 ? '' : '(exit $exitCode)'}';
        },
        stderrSub: stderrSub,
      );
      return client;
    } on Object {
      unawaited(stderrSub.cancel());
      rpc.close();
      process.stdin.close();
      process.kill();
      await process.exitCode.timeout(
        const Duration(seconds: 2),
        onTimeout: () => -1,
      );
      rethrow;
    }
  }

  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    try {
      await rpc
          .sendRequest('session/close', {'sessionId': connection.sessionId})
          .timeout(const Duration(milliseconds: 500));
    } catch (_) {
      // Best effort; the process may already be gone.
    }
    connection.close();
    rpc.close();
    try {
      await process.stdin.close();
    } catch (_) {}
    final exited = await process.exitCode.timeout(
      const Duration(seconds: 2),
      onTimeout: () => -1,
    );
    if (exited == -1) process.kill();
    await _stderrSub.cancel();
  }
}

/// The TUI handle for an external ACP session.
final class AcpRemoteTuiSession implements TuiSessionHandle {
  AcpRemoteTuiSession(this._client) : _connection = _client.connection;
  final AcpClientSession _client;
  final AcpClientConnection _connection;
  @override
  final SessionTerminal terminal = SessionTerminal();
  bool _closed = false;

  @override
  SessionView createView({
    bool showConfig = false,
    SessionRole role = SessionRole.controller,
  }) => SessionView(
    _connection,
    presentationForAcpClient(_connection),
    showConfig: showConfig,
  );

  @override
  Never spawn([String? model]) => throw UnsupportedError(
    'An ACP client session cannot spawn local sessions',
  );

  @override
  ConsoleWorkspace? createWorkspace() => null;

  @override
  bool get canCancel => !_closed && _connection.status.canCancel;

  @override
  void cancel() {
    if (_closed) return;
    _connection.cancel(
      _connection.status.cancellableWork.map((work) => work.id),
      reason: 'escape',
    );
  }

  @override
  Future<void> shutdown() async {
    if (_closed) return;
    _closed = true;
    await _client.shutdown();
    if (!_connection.isClosed) _connection.close();
    terminal.closeInput();
  }
}

final class _BoundedText {
  _BoundedText(this.limit);
  final int limit;
  final _buffer = StringBuffer();
  String get text => _buffer.toString();

  void add(String chunk) {
    _buffer.write(chunk);
    if (_buffer.length <= limit) return;
    final value = _buffer.toString();
    _buffer
      ..clear()
      ..write(value.substring(value.length - limit));
  }
}
