/// The plugin-tool path end to end through the registry seam (no host, no
/// toolchain — the fake IS the WIT seam stub): prepareTurn lists the
/// host registry's declared tools into the turn snapshot under their
/// namespaced names, the executor routes the model's call back through
/// the port with the JSON-encoded args, the 256KB output cap truncates,
/// a registry failure lands as tool-level error content, and an
/// unloaded entry's tools vanish from the next turn's snapshot.
library;

import 'dart:convert';

import 'package:tina_core/tina_core.dart' show Terminal;
import 'package:tina_engine_2/tina_engine_2.dart'
    show
        AgentLoop,
        Input,
        ScriptedProvider,
        ToolFinished,
        ToolUseBlock,
        scriptedReply;
import 'package:test/test.dart';
import 'package:tina_wasm/src/plugin_admin.dart';
import 'package:tina_wasm/src/plugin_manager.dart';
import 'package:tina_wasm/src/prompt_bridge_types.dart';
import 'package:tina_wasm/src/registry_port.dart';

final class _RecordingBridge implements PromptPluginHostBridge {
  @override
  PromptBridgeResult<String> open() => PromptBridgeResult<String>.ok('lease-1');

  @override
  Future<PromptBridgeResult<String>> onPrompt({
    required String lease,
    required String sessionId,
    required String model,
  }) async =>
      const PromptBridgeResult<String>.error(PromptBridgeFailure.denied);

  @override
  PromptBridgeResult<void> close({required String lease}) =>
      const PromptBridgeResult<void>.ok(null);
}

final class _CaptureTerminal implements Terminal {
  final lines = <String>[];

  @override
  void writeln([String? line]) => lines.add(line ?? '');

  @override
  Future<String> ask(String prompt) => Future<String>.value('');
}

/// The fake WIT seam for the tool path: a configurable tools listing and
/// a configurable execution outcome, with everything the admin plugin's
/// other calls touch recorded or trivially ok.
final class _ToolsRegistryPort implements PluginRegistryPort {
  @override
  void declareBundled({
    required String id,
    required String artifact,
    required bool prompt,
    required bool input,
  }) => throw UnsupportedError('only the session catalog declares bundled plugins');

  @override
  Future<String?> onInput({required String id, required String text}) async =>
      throw UnimplementedError();

  _ToolsRegistryPort();

  /// What `list-tools` answers this turn (the host's namespaced listing).
  List<RegistryTool> tools = const [];

  /// What `execute-tool` answers: the output string (the fixture echo).
  String output = 'echo: hi';

  /// When set, `execute-tool` throws this (the engine-side error label).
  Object? executeFailure;

  /// Every executed (namespaced name, args JSON) pair, in order.
  final executed = <({String namespacedName, String argsJson})>[];

  @override
  Future<List<RegistryTool>> listTools() async => tools;

  @override
  Future<RegistryCompilerInstallInfo> compilerInstallInfo() async =>
      const RegistryCompilerInstallInfo(
        installed: true,
        stale: false,
        tag: '3.14.0',
        sizeBytes: 0,
        url: '',
      );

  @override
  Future<RegistryCompilerInstallInfo> installCompiler() async =>
      compilerInstallInfo();

  @override
  Future<String> executeTool({
    required String namespacedName,
    required String argsJson,
  }) async {
    executed.add((namespacedName: namespacedName, argsJson: argsJson));
    final failure = executeFailure;
    if (failure != null) throw failure;
    return output;
  }

  @override
  Future<RegistryCompile> compile(String sourceDir) =>
      Future.error(const PluginBuildViaRegistryException('unavailable'));

  @override
  Future<RegistryCompile> compileCustom(String sourceDir) =>
      Future.error(const PluginBuildViaRegistryException('unavailable'));

  @override
  Future<RegistryOutcome> load({
    required String id,
    required String artifact,
    required List<String> grants,
  }) async =>
      const RegistryOutcome.ok();

  @override
  Future<RegistryOutcome> unload({required String id}) async =>
      const RegistryOutcome.ok();

  @override
  Future<RegistryOutcome> reload({required String id}) async =>
      const RegistryOutcome.ok();

  @override
  Future<List<RegistryEntryStatus>> listPlugins() async => const [];

  @override
  Future<String> prompt({
    required String id,
    required String sessionId,
    required String model,
  }) async =>
      'fake $id section';

  @override
  bool consented({required String artifactHash}) => true;

  @override
  void rememberConsent({required String artifactHash}) {}
}

const _echoSchema =
    '{"type":"object","properties":{"text":{"type":"string"}},'
    '"required":["text"]}';

RegistryTool _echoTool({String id = 'greet'}) => RegistryTool(
      namespacedName: '${id}__echo',
      name: 'echo',
      description: 'Echo the given text back.',
      inputSchema: _echoSchema,
    );

void main() {
  late _RecordingBridge bridge;
  late PluginManager manager;
  late _CaptureTerminal terminal;

  setUp(() {
    bridge = _RecordingBridge();
    manager = PluginManager(bridge: bridge);
    terminal = _CaptureTerminal();
  });

  /// One loop with [admin] mounted, one turn whose scripted reply makes
  /// the model call [tool] with [input]; returns the finished tool
  /// events (result content + error flag).
  Future<List<ToolFinished>> runToolCall(
    WasmPluginAdminPlugin admin,
    String tool,
    Map<String, dynamic> input, {
    String id = 'u1',
  }) async {
    final provider = ScriptedProvider([
      scriptedReply(
        '',
        calls: [ToolUseBlock(id: 't-$id', name: tool, input: input)],
      ),
      scriptedReply('done'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [admin]);
    loop.mountPlugin(admin);
    final finished = <ToolFinished>[];
    final sub = loop.toolActivity
        .listen((event) { if (event is ToolFinished) finished.add(event); });
    try {
      await loop.runTurn(Input('run $tool', id: id));
    } finally {
      await sub.cancel();
    }
    return finished;
  }

  test('the host registry tools ride the turn snapshot and the executor '
      'routes back through the port', () async {
    final port = _ToolsRegistryPort()..tools = [_echoTool()];
    final admin = WasmPluginAdminPlugin(
      manager: manager,
      terminal: terminal,
      registry: port,
    );

    final finished = await runToolCall(admin, 'greet__echo', {'text': 'hi'});

    // The snapshot the model saw carried the namespaced tool with the
    // plugin-tool description wrapper and the plugin's JSON schema.
    expect(finished, hasLength(1));
    expect(finished.single.result.isError, isFalse);
    expect(finished.single.result.content, 'echo: hi');
    // The executor routed the call back with the JSON-encoded args.
    expect(port.executed, hasLength(1));
    expect(port.executed.single.namespacedName, 'greet__echo');
    expect(port.executed.single.argsJson, jsonEncode({'text': 'hi'}));
  });

  test('the namespaced tool appears in the request the provider sees',
      () async {
    final port = _ToolsRegistryPort()..tools = [_echoTool()];
    final admin = WasmPluginAdminPlugin(
      manager: manager,
      terminal: terminal,
      registry: port,
    );
    final provider = ScriptedProvider([scriptedReply('done')]);
    final loop = AgentLoop(provider: provider, plugins: [admin]);
    loop.mountPlugin(admin);
    await loop.runTurn(Input('hello', id: 'u1'));

    final byName = {
      for (final tool in provider.requests.single.tools) tool.name: tool,
    };
    expect(byName, contains('greet__echo'));
    expect(
      byName['greet__echo']!.description,
      contains('Plugin tool (greet__echo)'),
    );
    expect(byName['greet__echo']!.inputSchema['type'], 'object');
    expect(byName['greet__echo']!.inputSchema['required'], contains('text'));
  });

  test('output beyond the 256KB cap truncates with a visible marker',
      () async {
    final port = _ToolsRegistryPort()
      ..tools = [_echoTool()]
      ..output = 'x' * (256 * 1024 + 10);
    final admin = WasmPluginAdminPlugin(
      manager: manager,
      terminal: terminal,
      registry: port,
    );

    final finished = await runToolCall(admin, 'greet__echo', {'text': 'hi'});

    expect(finished, hasLength(1));
    expect(finished.single.result.isError, isFalse);
    expect(
      finished.single.result.content,
      contains('[plugin tool output truncated at 256KB]'),
    );
    expect(finished.single.result.content.length, lessThan(256 * 1024 + 100));
  });

  test('a registry failure is tool-level error content, not a crash',
      () async {
    final port = _ToolsRegistryPort()
      ..tools = [_echoTool()]
      ..executeFailure = const PluginBuildViaRegistryException('failed');
    final admin = WasmPluginAdminPlugin(
      manager: manager,
      terminal: terminal,
      registry: port,
    );

    final finished = await runToolCall(admin, 'greet__echo', {'text': 'hi'});

    expect(finished, hasLength(1));
    expect(finished.single.result.isError, isTrue);
    expect(finished.single.result.content, contains('greet__echo failed'));
    expect(finished.single.result.content, contains('failed'));
  });

  test('an unloaded entry vanishes from the next turn snapshot', () async {
    final port = _ToolsRegistryPort()..tools = [_echoTool()];
    final admin = WasmPluginAdminPlugin(
      manager: manager,
      terminal: terminal,
      registry: port,
    );
    final provider = ScriptedProvider([
      scriptedReply('one'),
      scriptedReply('two'),
    ]);
    final loop = AgentLoop(provider: provider, plugins: [admin]);
    loop.mountPlugin(admin);
    await loop.runTurn(Input('first', id: 'u1'));
    expect(
      provider.requests.first.tools.map((t) => t.name),
      contains('greet__echo'),
    );

    // The entry was unloaded on the host: the next listing is empty and
    // the stale tool must not ride the next request.
    port.tools = const [];
    await loop.runTurn(Input('second', id: 'u2'));
    expect(
      provider.requests.last.tools.map((t) => t.name),
      isNot(contains('greet__echo')),
    );
  });
}
