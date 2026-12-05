/// The admin plugin's build tool wired through the host registry seam
/// (the fake IS the WIT seam stub — no toolchain, no host): compile via
/// the port, hash-keyed consent through the host's book, mount with no
/// grants, and the reload that re-opens the mounted entry with the
/// generation the registry reports.
library;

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
  PromptBridgeResult<String> open() =>
      PromptBridgeResult<String>.ok('lease-1');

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

/// The fake WIT seam: records everything the admin plugin asked the host
/// to do. The compile "artifact" is a fake path; the registry is a map of
/// id -> generation.
final class _FakeRegistryPort implements PluginRegistryPort {
  final compiles = <String>[];
  final loads = <({String id, String artifact, List<String> grants})>[];
  final reloads = <String>[];
  final unloads = <String>[];
  final consentedHashes = <String>{};
  var generationsById = <String, int>{};
  String? failCompileWith;

  @override
  Future<RegistryCompile> compile(String sourceDir) async {
    compiles.add(sourceDir);
    final failure = failCompileWith;
    if (failure != null) {
      throw PluginBuildViaRegistryException(failure);
    }
    return RegistryCompile(
      artifact: '/host/builds/plugin.component.wasm',
      sha256:
          'ae459aacabcd6e3aaee06f0398c97be7e2e6f07e7188ef48867530f7f367fd92',
    );
  }

  @override
  Future<RegistryOutcome> load({
    required String id,
    required String artifact,
    required List<String> grants,
  }) async {
    loads.add((id: id, artifact: artifact, grants: grants));
    generationsById[id] = (generationsById[id] ?? 0) + 1;
    return const RegistryOutcome.ok();
  }

  @override
  Future<RegistryOutcome> reload({required String id}) async {
    reloads.add(id);
    generationsById[id] = (generationsById[id] ?? 0) + 1;
    return const RegistryOutcome.ok();
  }

  @override
  Future<RegistryOutcome> unload({required String id}) async {
    unloads.add(id);
    return const RegistryOutcome.ok();
  }

  @override
  Future<List<RegistryEntryStatus>> listPlugins() async => [
        for (final entry in generationsById.entries)
          RegistryEntryStatus(
            id: entry.key,
            pluginId: 'example/greet',
            generation: entry.value,
            open: true,
            origin: 'local',
            artifactHash: 'ae459aac',
          ),
      ];

  @override
  bool consented({required String artifactHash}) =>
      consentedHashes.contains(artifactHash);

  @override
  void rememberConsent({required String artifactHash}) {
    consentedHashes.add(artifactHash);
  }
}

/// One loop with [admin] mounted, one turn whose scripted reply makes the
/// model call [tool] with [input]; returns the finished tool results'
/// contents (empty when the model never called the tool).
Future<List<String>> runToolCall(
  WasmPluginAdminPlugin admin,
  String tool,
  Map<String, dynamic> input, {
  String id = 'u1',
}) async {
  final provider = ScriptedProvider([
    scriptedReply('',
        calls: [ToolUseBlock(id: 't-$id', name: tool, input: input)]),
    scriptedReply('done'),
  ]);
  final loop = AgentLoop(provider: provider, plugins: [admin]);
  loop.mountPlugin(admin);
  final contents = <String>[];
  final sub = loop.toolActivity.listen((event) {
    if (event is ToolFinished) contents.add(event.result.content);
  });
  try {
    await loop.runTurn(Input('run $tool', id: id));
  } finally {
    await sub.cancel();
  }
  return contents;
}

void main() {
  test('plugin_build compiles through the host seam, asks consent once, '
      'mounts without grants', () async {
    final port = _FakeRegistryPort();
    final terminal = _CaptureTerminal();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: terminal,
      registry: port,
      consentPrompt: (_) async => true,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );

    expect(contents, hasLength(1), reason: contents.join('\n'));
    expect(port.compiles, ['/workspaces/greet-plugin']);
    // The mount carries NO grants: a local build never widens grants.
    expect(port.loads.single.grants, isEmpty);
    expect(port.loads.single.id, 'greet-plugin');
    // Consent was asked (the book was empty) and remembered on the host.
    expect(port.consentedHashes, hasLength(1));
    expect(contents.single, contains('origin local'));
    // The mount IS the attach in the registry composition: the flow's
    // reload re-opens the mounted entry, and the generation the registry
    // reports (load = 1, reload = 2) lands in the tool result.
    expect(contents.single,
        contains('reloaded: fresh instance live in the host registry'));
    expect(contents.single, contains('generation 2'));
    expect(port.reloads, hasLength(1));
  });

  test('a second build of the same hash does not re-ask consent',
      () async {
    final port = _FakeRegistryPort();
    var prompts = 0;
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async {
        prompts++;
        return true;
      },
    );
    await runToolCall(admin, WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'}, id: 'u1');
    await runToolCall(admin, WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'}, id: 'u2');
    expect(prompts, 1, reason: 'consent is once per artifact hash');
    expect(port.loads, hasLength(2));
  });

  test('declined consent installs nothing and reloads nothing', () async {
    final port = _FakeRegistryPort();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => false,
    );
    final contents = await runToolCall(admin,
        WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'});
    expect(contents.single, contains('consent declined'));
    expect(port.loads, isEmpty);
    expect(port.reloads, isEmpty);
  });

  test('a host-refused compile surfaces the variant, not a stack trace',
      () async {
    final port = _FakeRegistryPort()..failCompileWith = 'unavailable';
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => true,
    );
    final contents = await runToolCall(admin,
        WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'});
    expect(contents.single, contains('unavailable'));
    expect(port.loads, isEmpty);
  });

  test('plugin_status reports the host registry entries with generations',
      () async {
    final port = _FakeRegistryPort()..generationsById = {'greet-plugin': 2};
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => true,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginStatusTool,
      {},
    );
    expect(contents.single, contains('registry[greet-plugin]'));
    expect(contents.single, contains('example/greet'));
    expect(contents.single, contains('generation 2'));
  });

  test('without a registry port the build tool reports the honest '
      'front-end fallback (unchanged)', () async {
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
    );
    final contents = await runToolCall(admin,
        WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'});
    expect(
      contents.single,
      contains('/plugins build /workspaces/greet-plugin'),
    );
  });
}
