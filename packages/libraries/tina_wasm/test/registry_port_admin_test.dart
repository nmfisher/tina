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

/// The fake WIT seam: records everything the admin plugin asked the host
/// to do. The compile "artifact" is a fake path; the registry is a map of
/// id -> generation.
final class _FakeRegistryPort implements PluginRegistryPort {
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

  final compiles = <String>[];
  final loads = <({String id, String artifact, List<String> grants})>[];
  final reloads = <String>[];
  final unloads = <String>[];
  final prompts = <String>[];
  final consentedHashes = <String>{};
  var generationsById = <String, int>{};
  String? failCompileWith;
  var failCompileAsCustomWorld = false;
  var customCompiles = <String>[];

  /// What `compiler-install-info` answers: by default "nothing installed"
  /// (a default host); tests set the install state they need.
  RegistryCompilerInstallInfo installInfo = const RegistryCompilerInstallInfo(
    installed: false,
    stale: false,
    tag: '3.14.0',
    sizeBytes: 14 * 1024 * 1024,
    url: 'https://example.invalid/libtina_dart_compiler-3.14.0-linux-x64.so.gz',
  );
  var installs = 0;
  Object? installFailure;

  /// "No toolchain": every compile fails until an install makes the
  /// add-on present — the host's behaviour with the add-on absent.
  var failCompileUntilInstalled = false;

  @override
  Future<RegistryCompilerInstallInfo> compilerInstallInfo() async => installInfo;

  @override
  Future<RegistryCompilerInstallInfo> installCompiler() async {
    installs++;
    final failure = installFailure;
    if (failure != null) throw failure;
    return installInfo = RegistryCompilerInstallInfo(
      installed: true,
      stale: false,
      tag: installInfo.tag,
      sizeBytes: installInfo.sizeBytes,
      url: installInfo.url,
    );
  }

  @override
  Future<RegistryCompile> compile(String sourceDir) async {
    compiles.add(sourceDir);
    if (failCompileAsCustomWorld) {
      throw const PluginBuildViaRegistryException('denied');
    }
    if (failCompileUntilInstalled &&
        !(installInfo.installed && !installInfo.stale)) {
      throw const PluginBuildViaRegistryException('failed');
    }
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
  Future<RegistryCompile> compileCustom(String sourceDir) async {
    customCompiles.add(sourceDir);
    return RegistryCompile(
      artifact: '/host/builds/custom.component.wasm',
      sha256:
          '1eaeb1525905e86a8f3ec1f2db8d38929c192ab9a1406b41a0ea5818ea808c66',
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
  Future<String> prompt({
    required String id,
    required String sessionId,
    required String model,
  }) async {
    prompts.add('prompt($id, $sessionId, $model)');
    return 'fake ${id} section (model=$model session=$sessionId)';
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
  Future<List<RegistryTool>> listTools() async => const [];

  @override
  Future<String> executeTool({
    required String namespacedName,
    required String argsJson,
  }) async {
    throw PluginBuildViaRegistryException('failed');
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
    scriptedReply(
      '',
      calls: [ToolUseBlock(id: 't-$id', name: tool, input: input)],
    ),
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
    expect(
      contents.single,
      contains('reloaded: fresh instance live in the host registry'),
    );
    expect(contents.single, contains('generation 1'));
    expect(port.reloads, isEmpty);
  });

  test('a second build of the same hash does not re-ask consent and does '
      'not duplicate-load', () async {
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
    await runToolCall(admin, WasmPluginAdminPlugin.pluginBuildTool, {
      'source_dir': '/workspaces/greet-plugin',
    }, id: 'u1');
    await runToolCall(admin, WasmPluginAdminPlugin.pluginBuildTool, {
      'source_dir': '/workspaces/greet-plugin',
    }, id: 'u2');
    expect(prompts, 1, reason: 'consent is once per artifact hash');
    // First build LOADS; the rebuild RELOADS the mounted id (the host
    // rejects duplicate loads) and the flow's own reload step skips —
    // one bounce per build.
    expect(port.loads, hasLength(1));
    expect(port.reloads, hasLength(1));
  });

  test('declined consent installs nothing and reloads nothing', () async {
    final port = _FakeRegistryPort();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => false,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(contents.single, contains('consent declined'));
    expect(port.loads, isEmpty);
    expect(port.reloads, isEmpty);
  });

  test(
    'a host-refused compile surfaces the variant, not a stack trace',
    () async {
      final port = _FakeRegistryPort()..failCompileWith = 'unavailable';
      final admin = WasmPluginAdminPlugin(
        manager: PluginManager(bridge: _RecordingBridge()),
        terminal: _CaptureTerminal(),
        registry: port,
        consentPrompt: (_) async => true,
      );
      final contents = await runToolCall(
        admin,
        WasmPluginAdminPlugin.pluginBuildTool,
        {'source_dir': '/workspaces/greet-plugin'},
      );
      expect(contents.single, contains('unavailable'));
      expect(port.loads, isEmpty);
    },
  );

  test(
    'plugin_status reports the host registry entries with generations',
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
    },
  );

  test('a non-standard WIT world asks once, then compiles via '
      'compile-custom and mounts', () async {
    final port = _FakeRegistryPort()..failCompileAsCustomWorld = true;
    final asks = <String>[];
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (build) async {
        asks.add('${build.name} ${build.version}');
        return true;
      },
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/custom-plugin'},
    );
    // The standard path refused (custom world); TWO human asks ride the
    // flow: the custom-world witgen ask, then the artifact-hash consent
    // for what actually got built.
    expect(port.compiles, ['/workspaces/custom-plugin']);
    expect(port.customCompiles, ['/workspaces/custom-plugin']);
    expect(asks, hasLength(2));
    expect(asks.first, contains('custom-wit'));
    expect(asks.last, contains('local-1eaeb1525905'));
    expect(port.loads.single.id, 'custom-plugin');
    expect(contents.single, contains('reloaded: fresh instance'));
  });

  test('with no compiler add-on, plugin_build asks to download it, '
      'installs, and compiles again', () async {
    // The first compile fails ("no toolchain": the host's add-on is
    // absent); the flow asks the human with the download question, the
    // host installs, and the retried compile succeeds and mounts.
    final port = _FakeRegistryPort()..failCompileUntilInstalled = true;
    final asks = <String>[];
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (build) async {
        asks.add(build.consentQuestion ?? 'build ask ${build.name}');
        return true;
      },
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(port.installs, 1, reason: contents.single);
    expect(port.compiles, hasLength(2), reason: 'the failure, then the retry');
    expect(asks, hasLength(2), reason: asks.join('\n'));
    expect(asks.first, contains('Download the Dart compiler add-on (Dart 3.14.0, ~14 MB)'));
    expect(asks.first, contains('Dart 3.14.0'));
    expect(asks.last, contains('build ask'), reason: 'then the artifact consent');
    expect(port.loads.single.id, 'greet-plugin');
    expect(contents.single, contains('reloaded: fresh instance'));
  });

  test('declining the add-on download is a clean failure naming the fix',
      () async {
    final port = _FakeRegistryPort()..failCompileUntilInstalled = true;
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (build) async => build.consentQuestion == null,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(port.installs, 0, reason: 'declined: no install');
    expect(port.compiles, hasLength(1), reason: 'no retry');
    expect(contents.single, contains('download was declined'));
    expect(contents.single, contains('tina compiler install'));
    expect(port.loads, isEmpty);
  });

  test('a stale add-on is replaced without the download ask', () async {
    final port = _FakeRegistryPort()
      ..failCompileUntilInstalled = true
      ..installInfo = const RegistryCompilerInstallInfo(
        installed: true,
        stale: true,
        tag: '3.14.0',
        sizeBytes: 14 * 1024 * 1024,
        url: 'https://example.invalid/libtina_dart_compiler-3.14.0.so.gz',
      );
    final asks = <String>[];
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (build) async {
        asks.add(build.consentQuestion ?? 'build ask');
        return true;
      },
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(port.installs, 1, reason: contents.single);
    expect(asks, ['build ask'], reason: 'only the artifact consent');
    expect(port.loads, hasLength(1));
  });

  test('a genuine compile failure with the add-on installed never offers '
      'the download', () async {
    final port = _FakeRegistryPort()..failCompileWith = 'failed';
    port.installInfo = const RegistryCompilerInstallInfo(
      installed: true,
      stale: false,
      tag: '3.14.0',
      sizeBytes: 0,
      url: '',
    );
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => true,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(port.installs, 0);
    expect(port.compiles, hasLength(1));
    expect(contents.single, contains('failed'));
    expect(contents.single, isNot(contains('Dart compiler add-on')));
  });

  test('an unbaked host with nothing to download is a plain failure, not '
      'the download ask', () async {
    // installed == false and no url: no add-on is baked into this build
    // and none is installed, so there is nothing `install-compiler` could
    // fetch — the failure is reported as it stands (PR #112 review).
    final port = _FakeRegistryPort()..failCompileWith = 'failed';
    port.installInfo = const RegistryCompilerInstallInfo(
      installed: false,
      stale: false,
      tag: '',
      sizeBytes: 0,
      url: '',
    );
    final asks = <String>[];
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (build) async {
        asks.add(build.consentQuestion ?? 'build ask');
        return true;
      },
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(port.installs, 0);
    expect(port.compiles, hasLength(1));
    expect(asks, isEmpty);
    expect(contents.single, contains('failed'));
    expect(contents.single, isNot(contains('Dart compiler add-on')));
  });

  test('declining the custom-world ask is a clean failure', () async {
    final port = _FakeRegistryPort()..failCompileAsCustomWorld = true;
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => false,
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/custom-plugin'},
    );
    expect(contents.single, contains('custom-world compile declined'));
    expect(port.customCompiles, isEmpty);
    expect(port.loads, isEmpty);
  });

  test('plugin_load mounts by id and plugin_unload drops it', () async {
    final port = _FakeRegistryPort();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
      registry: port,
      consentPrompt: (_) async => true,
    );
    final load = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginLoadTool,
      {'id': 'greet', 'artifact': '/host/builds/greet.component.wasm'},
    );
    expect(load.single, contains('loaded greet'));
    expect(port.loads.single.id, 'greet');
    expect(port.loads.single.grants, isEmpty);

    final unload = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginUnloadTool,
      {'id': 'greet'},
      id: 'u2',
    );
    expect(unload.single, contains('unloaded greet'));
    expect(port.unloads, ['greet']);
  });

  test('onPrompt runs every mounted plugin through the host prompt with '
      'the turn session id and live model name', () async {
    final port = _FakeRegistryPort()
      ..generationsById = {'greet': 3, 'second': 1};
    final terminal = _CaptureTerminal();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: terminal,
      registry: port,
      consentPrompt: (_) async => true,
    );
    final provider = ScriptedProvider(
      [scriptedReply('hi')],
      model: 'claude-opus',
    );
    final loop = AgentLoop(provider: provider, plugins: [admin]);
    loop.mountPlugin(admin);
    await loop.runTurn(Input('hello', id: 'turn-7'));

    // The live provider model rides every plugin prompt frame — exact
    // strings, not a shape check: an empty model used to pass vacuously
    // because the third split part was just the closing paren. The model
    // reaches the hook through TurnContext.modelName, which the loop's
    // phase copies must carry.
    expect(port.prompts, hasLength(2), reason: 'one frame per mounted entry');
    expect(
      port.prompts,
      containsAll([
        'prompt(greet, turn-7, claude-opus)',
        'prompt(second, turn-7, claude-opus)',
      ]),
    );

    final sections = admin.lastPromptSectionsForTest();
    expect(sections.any((s) => s.contains('fake greet section')), isTrue);
    expect(sections.any((s) => s.contains('fake second section')), isTrue);
  });

  test('onPrompt runs every mounted plugin through the host prompt and '
      'adds its section', () async {
    final port = _FakeRegistryPort()
      ..generationsById = {'greet': 3, 'second': 1};
    final terminal = _CaptureTerminal();
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: terminal,
      registry: port,
      consentPrompt: (_) async => true,
    );
    final provider = ScriptedProvider([scriptedReply('hi')]);
    final loop = AgentLoop(provider: provider, plugins: [admin]);
    loop.mountPlugin(admin);
    await loop.runTurn(Input('hello', id: 'turn-7'));

    expect(
      port.prompts,
      // The provider's default model ('scripted') threads through the
      // phase copies now; an empty frame here would mean the copy lost
      // modelName.
      containsAll([
        'prompt(greet, turn-7, scripted)',
        'prompt(second, turn-7, scripted)',
      ]),
    );
    final sections = admin.lastPromptSectionsForTest();
    expect(sections.any((s) => s.contains('fake greet section')), isTrue);
  });

  test('without a registry port the build tool reports the honest '
      'front-end fallback (unchanged)', () async {
    final admin = WasmPluginAdminPlugin(
      manager: PluginManager(bridge: _RecordingBridge()),
      terminal: _CaptureTerminal(),
    );
    final contents = await runToolCall(
      admin,
      WasmPluginAdminPlugin.pluginBuildTool,
      {'source_dir': '/workspaces/greet-plugin'},
    );
    expect(
      contents.single,
      contains('/plugins build /workspaces/greet-plugin'),
    );
  });
}
