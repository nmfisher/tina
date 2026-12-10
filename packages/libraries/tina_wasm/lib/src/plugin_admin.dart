/// TUI/agent-facing plugin management command and tools (issue #85,
/// principal decision): `/plugins` shows the lease book, `/plugins
/// reload` drops the live lease and attaches a fresh plugin Store —
/// with the host's compile-on-load watch mode this picks up a rebuilt
/// artifact without restarting the engine.
///
/// The agent surface (commit 25) contributes the same lifecycle to the
/// loop as five tools — `plugin_build`, `plugin_reload`, `plugin_status`
/// and the registry-backed `plugin_load`/`plugin_unload` — plus one
/// prompt section describing them. The build
/// tool runs the shared commit-24 [PluginBuildFlow] (the same
/// implementation the TUI's `/plugins build` command drives; one
/// implementation, two surfaces) when the composition supplies its
/// compile/install seams; the engine component cannot spawn processes,
/// so a composition without the seams gets the honest host-side
/// fallback, exactly like the command's `build` argument.
///
/// Deliberately lifecycle-only: no prompt surface beyond the one
/// capability section, no approval behavior. The prompt adapter shares
/// this plugin's [PluginManager], so a reload is adopted by the next
/// prompt automatically; an in-flight prompt observes the lease change
/// and discards itself instead of writing through a retired store.
library;

import 'dart:convert'
    show jsonDecode, jsonEncode, utf8;

import 'package:tina_core/tina_core.dart'
    show Command, Terminal, ToolResult, ToolSchema;
import 'package:tina_engine_2/tina_engine_2.dart'
    show AgentLoop, AgentPlugin, ToolExecutionContext, TurnContext;
import 'package:tina_plugin_registry/build_flow.dart'
    show
        CompilerInstallInfo,
        LocalConsentBook,
        LocalPluginBuild,
        PluginBuildException,
        PluginBuildFlow,
        PluginCompilerInstallRequired,
        PluginCustomWorldRequired;

import 'plugin_manager.dart';
import 'prompt_bridge_types.dart';
import 'registry_port.dart';

/// The attached plugin artifact's provenance, surfaced in /plugins
/// status. Supplied by the composition root from the launch
/// environment (the launcher passes the active plugin's origin, hash
/// and build timestamp); null keeps status as it was.
final class PluginArtifactOrigin {
  const PluginArtifactOrigin({required this.origin, this.hash, this.builtAt});

  /// 'local' (built with plugins build) or 'registry'.
  final String origin;
  final String? hash;
  final String? builtAt;
}

final class WasmPluginAdminPlugin extends AgentPlugin {
  WasmPluginAdminPlugin({
    required PluginManager manager,
    required Terminal terminal,
    this.artifact,
    this.buildArtifact,
    this.consent,
    this.consentPrompt,
    this.registry,
  }) : _manager = manager,
       _terminal = terminal;

  static const pluginId = 'tina/wasm-plugin-admin';

  /// `plugin_build(source_dir)`: compile + install, consent by hash,
  /// auto-reload when a plugin is attached.
  static const pluginBuildTool = 'plugin_build';

  /// `plugin_reload()`: close the live lease, attach a fresh Store.
  static const pluginReloadTool = 'plugin_reload';

  /// `plugin_status()`: lease book + artifact provenance.
  static const pluginStatusTool = 'plugin_status';

  /// `plugin_load(id, artifact)`: mount a built artifact in the host's
  /// dynamic registry (no grants; the capability gate stays).
  static const pluginLoadTool = 'plugin_load';

  /// `plugin_unload(id)`: drop the entry (release-plugin runs).
  static const pluginUnloadTool = 'plugin_unload';

  final PluginManager _manager;
  final Terminal _terminal;
  final PluginArtifactOrigin? artifact;

  /// The shared build flow's compile-and-install seam: compiles a
  /// plugin source directory with the local toolchain and installs the
  /// artifact (origin local), or throws [PluginBuildException] with a
  /// clean message. The engine component has no local toolchain, so a
  /// composition supplies this (and [consent] and [consentPrompt]) only
  /// where builds can actually run; all three must be present together.
  final Future<LocalPluginBuild> Function(String sourcePath)? buildArtifact;

  /// The hash-keyed local consent book for [pluginBuildTool].
  final LocalConsentBook? consent;

  /// The consent prompt for a new artifact hash (a human decision; the
  /// TUI surfaces a modal, a headless composition may answer through
  /// its approvals channel).
  final Future<bool> Function(LocalPluginBuild build)? consentPrompt;

  /// The host's dynamic registry (`tina:plugin-admin/registry`): compile
  /// rides the trusted compile service through the WIT boundary, load/
  /// unload/reload drive the multi-plugin registry, and the consent book
  /// is the host's durable hash-keyed store. When present — together with
  /// [consentPrompt] — the build tool works even though this component
  /// has no local toolchain: the host owns the pipeline.
  final PluginRegistryPort? registry;

  PluginBuildFlow? _flow;
  PromptBridgeResult<String>? _lastReload;

  /// The registry id the last successful port-backed mount installed, so
  /// the flow's reload targets the mounted entry (the manager's lease
  /// tracks only the boot-time plugin).
  String? _lastMountedId;

  /// Set by the install when it mounted the fresh bytes itself; the
  /// flow's reload step then skips its own registry bounce.
  bool _freshMount = false;

  /// The loop (saved at mount) so plugin tools can register executors
  /// dynamically as they come and go.
  AgentLoop? _loop;

  /// Plugin-declared tools, keyed by their namespaced loop name.
  /// Refreshed in prepareTurn (before the loop pins the turn's tool
  /// set); unload removes an entry and the next prepareTurn drops its
  /// schema.
  final Map<String, ToolSchema> _pluginToolSchemas = {};

  /// The shared commit-24 flow with this plugin's manager bound as the
  /// reload/attached side. Two compositions: a native one supplies
  /// [buildArtifact]+[consent] (it owns the toolchain); the wasm engine
  /// supplies [registry] (the host owns the pipeline and the registry).
  /// Either way [consentPrompt] must be present — consent is a human
  /// decision, never inferred.
  PluginBuildFlow? get _buildFlow {
    final existing = _flow;
    if (existing != null) return existing;
    final consentPrompt = this.consentPrompt;
    final registry = this.registry;
    if (registry != null && consentPrompt != null) {
      return _flow = PluginBuildFlow(
        buildArtifact: (sourcePath) async {
          final build = await _buildViaRegistry(registry, sourcePath);
          _lastMountedId = build.name;
          return build;
        },
        installCompiler: (info) async {
          // The Dart compiler add-on (dart2wasm as a downloadable library).
          // A stale one is replaced without asking — the user consented to
          // having it when they installed it; an absent one is a
          // humanOnly ask, like a build install. The host verifies the
          // download against its baked digest before anything runs.
          if (!info.stale) {
            final approved = await consentPrompt(
              LocalPluginBuild(
                name: 'dart-compiler',
                version: info.tag,
                hash: info.url,
                componentPath: info.url,
                builtAt: DateTime.now().toUtc(),
                // No release name: a released tina fetches the add-on from
                // its own release (the URL baked into the host), a dev
                // build from the dart-embedder one.
                consentQuestion:
                    'Download the Dart compiler add-on (Dart ${info.tag}, '
                    '${info.sizeDescription}) and install it for this tina? '
                    'It is the Dart-to-wasm compiler plugins are built with, '
                    'verified (sha256) before anything runs.',
              ),
            );
            if (!approved) {
              throw PluginBuildException(
                'the Dart compiler add-on download was declined: plugins '
                'cannot be compiled without it (tina compiler install, or '
                'the dev toolchain flags)',
              );
            }
          }
          try {
            await registry.installCompiler();
          } on PluginBuildViaRegistryException catch (error) {
            throw PluginBuildException(
              'installing the Dart compiler add-on failed (${error.label})',
            );
          }
        },
        customCompile: (sourcePath) async {
          // A non-standard WIT world: witgen is the rare path, gated by
          // the human's explicit answer here and the host's launch flag.
          final approved = await consentPrompt(_customWorldBuild(sourcePath));
          if (!approved) {
            throw PluginBuildException(
              'custom-world compile declined: witgen would run on a WIT '
              'world outside the pinned standard world',
            );
          }
          final RegistryCompile compiled;
          try {
            compiled = await registry.compileCustom(sourcePath);
          } on PluginBuildViaRegistryException catch (error) {
            throw PluginBuildException(error.toString());
          }
          final hash = compiled.sha256;
          final name = _registryIdFor(sourcePath);
          final build = LocalPluginBuild(
            name: name,
            version: 'local-${hash.substring(0, 12)}',
            hash: hash,
            componentPath: compiled.artifact,
            builtAt: DateTime.now().toUtc(),
            install: () async {
              // Load-if-absent-else-reload, the same contract as the
              // standard path: a rebuild reuses the registry id, and the
              // host re-reads the artifact path on reload — one mount per
              // build, no duplicate-id bounce. The install mounts the
              // fresh bytes itself, so the flow's reload step skips.
              final mounted = await registry.listPlugins().then(
                (entries) => entries.any((entry) => entry.id == name),
              );
              final outcome = mounted
                  ? await registry.reload(id: name)
                  : await registry.load(
                      id: name,
                      artifact: compiled.artifact,
                      grants: const [],
                    );
              if (outcome.failure case final failure?) {
                throw PluginBuildException(
                  'the host registry refused the mount ($failure)',
                );
              }
              _freshMount = true;
            },
          );
          _lastMountedId = name;
          return build;
        },
        consent: _PortConsentBook(registry),
        prompt: consentPrompt,
        notice: _terminal.writeln,
        attached: () => _lastMountedId != null,
        reload: () async {
          final id = _lastMountedId!;
          if (_freshMount) {
            // The install already mounted the fresh bytes (load-or-
            // reload); a second bounce would be a no-op generation bump.
            _freshMount = false;
            _lastReload = PromptBridgeResult<String>.ok(id);
            return;
          }
          final outcome = await registry.reload(id: id);
          _lastReload = switch (outcome.failure) {
            null => PromptBridgeResult<String>.ok(id),
            final failure => PromptBridgeResult<String>.error(switch (failure) {
              RegistryFailure.denied => PromptBridgeFailure.denied,
              RegistryFailure.unavailable => PromptBridgeFailure.unavailable,
              RegistryFailure.failed => PromptBridgeFailure.failed,
            }),
          };
        },
      );
    }
    final buildArtifact = this.buildArtifact;
    final consent = this.consent;
    if (buildArtifact == null || consent == null || consentPrompt == null) {
      return null;
    }
    return _flow = PluginBuildFlow(
      buildArtifact: buildArtifact,
      consent: consent,
      prompt: consentPrompt,
      notice: _terminal.writeln,
      attached: () => _manager.isOpen,
      reload: () async {
        _lastReload = _manager.reload();
      },
    );
  }

  /// Compiles through the host's trusted service and returns the shared
  /// flow's build record; `install` mounts the artifact in the host
  /// registry under a sanitized id. The host already ran the hook-free
  /// pipeline — component bytes never cross this boundary, only the
  /// artifact path and its hash (which is the consent key).
  Future<LocalPluginBuild> _buildViaRegistry(
    PluginRegistryPort registry,
    String sourcePath,
  ) async {
    final name = _registryIdFor(sourcePath);
    final RegistryCompile compiled;
    try {
      compiled = await registry.compile(sourcePath);
    } on PluginBuildViaRegistryException catch (error) {
      if (error.label == RegistryFailure.denied.label) {
        // The standard path refuses non-standard worlds; the flow may
        // offer the consented custom-world compile.
        throw PluginCustomWorldRequired(
          'the source targets a non-standard WIT world',
        );
      }
      if (error.label == RegistryFailure.failed.label) {
        // A failed compile with no compiler add-on installed is the
        // "no toolchain" case: the host says so on its stderr, and the
        // cheap info call tells it apart from a real compile failure.
        // A host with a dev SDK or a named library reports `installed`
        // whatever the add-on's state, so a genuine failure there (a Dart
        // syntax error) is only a failure; and with nothing to fetch (an
        // unbaked build: no url) there is no download to offer either.
        final info = await registry.compilerInstallInfo();
        if ((!info.installed || info.stale) && info.url.isNotEmpty) {
          throw PluginCompilerInstallRequired(
            'the Dart compiler add-on is not installed',
            info: CompilerInstallInfo(
              installed: info.installed,
              stale: info.stale,
              tag: info.tag,
              sizeBytes: info.sizeBytes,
              url: info.url,
            ),
          );
        }
      }
      throw PluginBuildException(error.toString());
    }
    final hash = compiled.sha256;
    return LocalPluginBuild(
      name: name,
      version: 'local-${hash.substring(0, 12)}',
      hash: hash,
      componentPath: compiled.artifact,
      builtAt: DateTime.now().toUtc(),
      install: () async {
        // Load-if-absent-else-reload: a rebuild writes the same artifact
        // path (deterministic per source dir), and the host re-reads that
        // path on reload — one mount per build, no duplicate-id bounce.
        final mounted = await registry.listPlugins().then(
          (entries) => entries.any((entry) => entry.id == name),
        );
        final outcome = mounted
            ? await registry.reload(id: name)
            : await registry.load(
                id: name,
                artifact: compiled.artifact,
                // A local build never widens grants: mount with none. The
                // capability gate stays exactly as for any other plugin.
                // (Per-grant consent rides the registry design's install
                // manifest flow — the §2 vocabulary is enforced host-side
                // at load; the mount ask carries the real requested set.)
                grants: const [],
              );
        if (outcome.failure case final failure?) {
          throw PluginBuildException(
            'the host registry refused the mount ($failure)',
          );
        }
        _freshMount = true;
      },
    );
  }

  /// The consent ask for the custom-world rare path: witgen runs on a
  /// WIT world outside the pinned snapshot.
  LocalPluginBuild _customWorldBuild(String sourcePath) => LocalPluginBuild(
    name: _registryIdFor(sourcePath),
    version: 'custom-wit',
    hash: 'custom-world',
    componentPath: sourcePath,
    builtAt: DateTime.now().toUtc(),
  );

  /// The registry id for a source dir: its basename, sanitized.
  String _registryIdFor(String sourcePath) {
    final trimmed = sourcePath.trim().replaceAll(RegExp(r'[/\\]+$'), '');
    final base = trimmed.split(RegExp(r'[/\\]')).last;
    final sanitized = base
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9_-]+'), '-')
        // `__` is the loop-tool namespace separator — the host refuses
        // registry ids containing it — so collapse underscore runs: a
        // my__plugin directory must not produce an id load() rejects.
        .replaceAll(RegExp(r'_{2,}'), '-');
    return sanitized.isEmpty ? 'local-plugin' : sanitized;
  }

  @override
  String get id => pluginId;

  @override
  List<ToolSchema> get tools => [
    ToolSchema(
      name: pluginBuildTool,
      description:
          'Build a plugin from its Dart source directory with '
          'the local toolchain and install it into the plugin cache '
          '(origin local). Consent is asked once per artifact hash; '
          'when a plugin is attached the fresh artifact is reloaded '
          'automatically. Not a general code-execution path: compiled '
          'artifacts pass the unchanged capability/policy gate.',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'source_dir': {
            'type': 'string',
            'description':
                'path of the plugin source directory '
                '(the package containing lib/component.dart or bin/<name>.dart)',
          },
        },
        'required': ['source_dir'],
      },
    ),
    ToolSchema(
      name: pluginReloadTool,
      description:
          'Reload the attached plugin artifact: drop the live '
          'lease and attach a fresh plugin instance. In-instance state '
          'not written through the artifact\'s persistence is lost.',
      inputSchema: const {'type': 'object', 'properties': <String, Object>{}},
    ),
    ToolSchema(
      name: pluginStatusTool,
      description:
          'Report the attached plugin: plugin id, origin '
          '(local or registry), artifact hash, build timestamp, lease '
          'and lifecycle counters.',
      inputSchema: const {'type': 'object', 'properties': <String, Object>{}},
    ),
    ToolSchema(
      name: pluginLoadTool,
      description:
          'Mount a built artifact in the host\'s dynamic registry: '
          'plugin_load(id, artifact) installs no grants — the '
          'capability gate stays exactly as for any other plugin. The '
          'plugin\'s prompt sections ride the next turn.',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'id': {
            'type': 'string',
            'description': 'the registry id to mount the artifact under',
          },
          'artifact': {
            'type': 'string',
            'description':
                'path of the compiled component the host build wrote',
          },
        },
        'required': ['id', 'artifact'],
      },
    ),
    ToolSchema(
      name: pluginUnloadTool,
      description:
          'Drop a registry entry: plugin_unload(id) runs the plugin\'s '
          'release-plugin lifecycle and retires the entry, so its '
          'prompt sections stop riding turns.',
      inputSchema: const {
        'type': 'object',
        'properties': {
          'id': {
            'type': 'string',
            'description': 'the registry id to unload',
          },
        },
        'required': ['id'],
      },
    ),
    ..._pluginToolSchemas.values,
  ];

  /// The one capability section (commit 25): the tools exist, when to
  /// use them, consent once per artifact hash, the fresh-instance state
  /// loss on reload, and the unchanged capability/policy gate — the
  /// build tool is not a general code-execution path.
  static const pluginLifecycleSection = '''
<plugin-lifecycle>
Plugin lifecycle tools: plugin_build(source_dir), plugin_reload() and
plugin_status(). Use them when the user asks to add or update a plugin, or
after editing a plugin's source. plugin_build compiles plugin source and
installs it (origin local); consent is asked once per artifact hash.
plugin_reload attaches a fresh plugin instance — in-instance state not
written through the artifact's persistence is lost. When a host registry
is mounted, plugin_load(id, artifact) mounts a built artifact and
plugin_unload(id) drops it (release-plugin runs). Building plugins is
not a general code-execution path: compiled artifacts pass the unchanged
capability/policy gate like any other plugin.
</plugin-lifecycle>''';

  /// The prompt sections the last onPrompt added (test surface; the
  /// registry routing completes inside onPrompt — the loop awaits it).
  final lastPromptSections = <String>[];

  List<String> lastPromptSectionsForTest() => lastPromptSections;

  @override
  Future<void> prepareTurn(TurnContext context) async {
    final registry = this.registry;
    if (registry == null) return;
    try {
      final tools = await registry.listTools();
      final fresh = <String, ToolSchema>{};
      for (final tool in tools) {
        // Per-tool validation, deliberately OUTSIDE the outer catch: one
        // plugin shipping a malformed schema must not abort the whole
        // listing — an abort would leave _pluginToolSchemas stale, still
        // carrying schemas for entries unloaded since last turn. Skip
        // just the bad tool; the map is rebuilt wholesale below either
        // way.
        final Object? decoded;
        try {
          decoded = jsonDecode(tool.inputSchema);
        } on FormatException {
          _terminal.writeln(
            'plugin tool ${tool.namespacedName}: inputSchema is not '
            'valid JSON; the tool is skipped this turn',
          );
          continue;
        }
        if (decoded is! Map<String, Object?>) {
          _terminal.writeln(
            'plugin tool ${tool.namespacedName}: inputSchema is not a '
            'JSON object; the tool is skipped this turn',
          );
          continue;
        }
        fresh[tool.namespacedName] = ToolSchema(
          name: tool.namespacedName,
          description:
              'Plugin tool (${tool.namespacedName}): '
              '${tool.description}',
          inputSchema: decoded,
        );
      }
      // Register executors for names not yet wired (mountOn ran once; the
      // loop map is additive). Stale names (entry unloaded) fail at
      // dispatch with a tool-level error and vanish from `tools` — the
      // model never sees them again.
      final loop = _loop;
      if (loop != null) {
        for (final name in fresh.keys) {
          if (!_pluginToolSchemas.containsKey(name)) {
            loop.registerExecutor(name, (input) => _runPluginTool(name, input));
          }
        }
      }
      _pluginToolSchemas
        ..clear()
        ..addAll(fresh);
    } on PluginBuildViaRegistryException {
      // Registry unavailable: native tools only this turn.
    } on Object {
      // A listing failure must not break the turn.
    }
  }

  /// Executes a plugin-declared tool: routes through the host registry
  /// into the plugin instance that owns it. Output is bounded (the same
  /// 256KB cap the outline carries); errors stay tool-level content.
  Future<ToolResult> _runPluginTool(
    String namespacedName,
    Map<String, Object?> input,
  ) async {
    final registry = this.registry;
    if (registry == null) {
      return ToolResult(
        'plugin tools need the host registry (this composition has none)',
        isError: true,
      );
    }
    const outputCap = 256 * 1024;
    try {
      final output = await registry.executeTool(
        namespacedName: namespacedName,
        argsJson: jsonEncode(input),
      );
      final encoded = utf8.encode(output);
      if (encoded.length > outputCap) {
        final truncated = utf8.decode(
          encoded.sublist(0, outputCap),
          allowMalformed: true,
        );
        return ToolResult(
          '$truncated\n[plugin tool output truncated at '
          '${outputCap ~/ 1024}KB]',
        );
      }
      return ToolResult(output);
    } on PluginBuildViaRegistryException catch (error) {
      return ToolResult(
        'plugin tool $namespacedName failed: ${error.label}',
        isError: true,
      );
    }
  }

  @override
  Future<void> onPrompt(TurnContext c) async {
    c.promptSections.add(pluginLifecycleSection);
    // Loaded plugins run on turns: every mounted registry entry gets its
    // prompt hook called (host-mediated into the plugin's own Store) and
    // the section lands in the turn. Failures degrade to a status line —
    // a broken plugin must not take the session down.
    //
    // Awaited, not fire-and-forget: the loop assembles the prompt only
    // after onPrompt returns, so a fire-and-forget ride could land its
    // sections a turn late — or never, if the future raced the turn's
    // teardown.
    final registry = this.registry;
    if (registry == null) return;
    final sessionId = c.input.id;
    final model = c.modelName;
    try {
      final entries = await registry.listPlugins();
      for (final entry in entries.where((entry) => entry.open)) {
        try {
          final section = await registry.prompt(
            id: entry.id,
            sessionId: sessionId,
            model: model,
          );
          if (section.isNotEmpty) {
            final wrapped =
                '<plugin ${entry.pluginId} generation ${entry.generation}>\n'
                '$section\n</plugin ${entry.pluginId}>';
            c.promptSections.add(wrapped);
            lastPromptSections.add(wrapped);
          }
        } on PluginBuildViaRegistryException catch (error) {
          c.promptSections.add(
            '<plugin ${entry.pluginId} error>${error.label}</plugin>',
          );
        }
      }
    } on Object catch (_) {
      // Registry unreachable: turns continue without plugin sections.
    }
  }

  @override
  void mountOn(AgentLoop loop) {
    _loop = loop;
    loop.registerContextExecutor(pluginBuildTool, _runBuild);
    loop.registerContextExecutor(pluginLoadTool, _runLoad);
    loop.registerContextExecutor(pluginUnloadTool, _runUnload);
    loop.registerContextExecutor(
      pluginReloadTool,
      (_, _) async => _runReload(),
    );
    loop.registerContextExecutor(pluginStatusTool, (_, _) => _runStatus());
  }

  Future<ToolResult> _runBuild(
    Map<String, Object?> input,
    ToolExecutionContext context,
  ) async {
    final source = input['source_dir'];
    if (source is! String || source.trim().isEmpty) {
      return ToolResult(
        'plugin_build requires source_dir: the plugin source directory path',
        isError: true,
      );
    }
    final flow = _buildFlow;
    if (flow == null) {
      // The honest fallback, mirroring the command's `build` argument:
      // this composition cannot compile (the engine component has no
      // local toolchain), so the build runs in the front end.
      return ToolResult(
        'plugin builds run where the toolchain lives: run '
        '/plugins build ${source.trim()} from the terminal session, or '
        'tina plugin build ${source.trim()} from the shell',
        isError: true,
      );
    }
    final report = await flow.run(source.trim());
    if (report.failure != null) {
      return ToolResult(
        'plugin build failed: ${report.failure}',
        isError: true,
      );
    }
    if (report.consentDeclined) {
      return ToolResult(
        'consent declined: nothing was installed and the previous artifact '
        'stays attached',
        isError: true,
      );
    }
    final build = report.build!;
    final lines = [
      'built ${build.name} ${build.version} (origin local, hash '
          '${build.hash.substring(0, 12)}…, built '
          '${build.builtAt.toUtc().toIso8601String()})',
    ];
    if (!report.attached) {
      lines.add(
        'plugin not attached: the artifact is installed and mounts '
        'on the next session (or /plugins reload when one is)',
      );
    } else if (report.reloaded) {
      final registry = this.registry;
      if (registry != null) {
        // The registry composition: the reload re-opened the mounted entry.
        final id = _lastMountedId ?? build.name;
        final entries = await registry.listPlugins();
        RegistryEntryStatus? entry;
        for (final candidate in entries) {
          if (candidate.id == id) entry = candidate;
        }
        lines.add(
          entry == null
              ? 'reload failed: the entry $id is not in the registry'
              : 'reloaded: fresh instance live in the host registry '
                    '(plugin ${entry.pluginId}, generation '
                    '${entry.generation})',
        );
      } else {
        final reload = _lastReload;
        final status = _manager.status();
        lines.add(switch (reload) {
          PromptBridgeOk(value: final lease) =>
            'reloaded: fresh store attached (lease $lease, '
                'lifecycle=${status.lifecycle}, reloads=${status.reloads})',
          PromptBridgeError(failure: final failure) =>
            'reload failed: ${failure.name} (lifecycle=${status.lifecycle})',
          null => 'reload offered (lifecycle=${status.lifecycle})',
        });
      }
    }
    return ToolResult(lines.join('\n'));
  }

  /// plugin_load(id, artifact): mount a built artifact in the host's
  /// dynamic registry (no grants — the capability gate stays).
  Future<ToolResult> _runLoad(
    Map<String, Object?> input,
    ToolExecutionContext context,
  ) async {
    final id = input['id'];
    final artifact = input['artifact'];
    if (id is! String ||
        id.isEmpty ||
        artifact is! String ||
        artifact.isEmpty) {
      return ToolResult(
        'plugin_load requires id and artifact (the path the host build '
        'wrote)',
        isError: true,
      );
    }
    final registry = this.registry;
    if (registry == null) {
      return ToolResult(
        'plugin_load needs the host registry (this composition has none)',
        isError: true,
      );
    }
    final outcome = await registry.load(
      id: id,
      artifact: artifact,
      grants: const [],
    );
    if (outcome.failure case final failure?) {
      return ToolResult('plugin_load failed: $failure', isError: true);
    }
    _lastMountedId = id;
    final entries = await registry.listPlugins();
    RegistryEntryStatus? entry;
    for (final candidate in entries) {
      if (candidate.id == id) entry = candidate;
    }
    return ToolResult(
      'loaded $id (plugin ${entry?.pluginId}, generation '
      '${entry?.generation}); its prompt sections ride the next turn',
    );
  }

  /// plugin_unload(id): drop the registry entry (the dispose lifecycle
  /// runs the plugin's release-plugin export).
  Future<ToolResult> _runUnload(
    Map<String, Object?> input,
    ToolExecutionContext context,
  ) async {
    final id = input['id'];
    if (id is! String || id.isEmpty) {
      return ToolResult('plugin_unload requires id', isError: true);
    }
    final registry = this.registry;
    if (registry == null) {
      return ToolResult(
        'plugin_unload needs the host registry (this composition has none)',
        isError: true,
      );
    }
    final outcome = await registry.unload(id: id);
    if (outcome.failure case final failure?) {
      return ToolResult('plugin_unload failed: $failure', isError: true);
    }
    if (_lastMountedId == id) {
      _lastMountedId = null;
      _freshMount = false;
    }
    return ToolResult(
      'unloaded $id (release-plugin ran; generation '
      'bookkeeping retired)',
    );
  }

  Future<ToolResult> _runReload() async {
    // The registry composition: reload the mounted entry in the host's
    // dynamic registry (generation advances; fresh instance).
    final registry = this.registry;
    if (registry != null) {
      return _runReloadViaRegistry(registry);
    }
    if (!_manager.isOpen) {
      return ToolResult(
        'no wasm plugin attached; nothing to reload',
        isError: true,
      );
    }
    return switch (_manager.reload()) {
      PromptBridgeOk(value: final lease) => ToolResult(
        'plugin ${_manager.status().pluginId} reloaded: fresh store '
        'attached (lease $lease, lifecycle='
        '${_manager.status().lifecycle}, opens='
        '${_manager.status().opens}, closes=${_manager.status().closes}, '
        'reloads=${_manager.status().reloads})',
      ),
      PromptBridgeError(failure: final failure) => ToolResult(
        'plugin reload failed: ${failure.name}',
        isError: true,
      ),
    };
  }

  Future<ToolResult> _runReloadViaRegistry(PluginRegistryPort registry) async {
    final id = _lastMountedId;
    if (id == null) {
      return ToolResult(
        'no plugin mounted in the host registry; build one first '
        '(plugin_build)',
        isError: true,
      );
    }
    final outcome = await registry.reload(id: id);
    if (outcome.failure case final failure?) {
      return ToolResult('plugin reload failed: $failure', isError: true);
    }
    final entries = await registry.listPlugins();
    RegistryEntryStatus? entry;
    for (final candidate in entries) {
      if (candidate.id == id) entry = candidate;
    }
    return ToolResult(
      'reloaded $id: fresh instance live in the host registry '
      '(plugin ${entry?.pluginId}, generation ${entry?.generation})',
    );
  }

  Future<ToolResult> _runStatus() async {
    final status = _manager.status();
    final lines = [
      'plugin ${status.pluginId}: '
          '${status.open ? 'open' : 'closed'} (lease ${_manager.lease ?? '-'})',
      'lifecycle=${status.lifecycle} opens=${status.opens} '
          'closes=${status.closes} reloads=${status.reloads} '
          'lastFailure=${status.lastFailure?.name ?? 'none'}',
    ];
    final artifact = this.artifact;
    if (artifact != null) {
      lines.add(
        'artifact: origin=${artifact.origin}'
        '${artifact.hash == null ? '' : ' hash=${artifact.hash}'}'
        '${artifact.builtAt == null ? '' : ' built=${artifact.builtAt}'}',
      );
    } else {
      lines.add('artifact: provenance not reported by the launcher');
    }
    // The host registry's live entries with their generations — the
    // dynamic layer the boot-time plugin is not part of.
    final registry = this.registry;
    if (registry != null) {
      final entries = await registry.listPlugins();
      if (entries.isEmpty) {
        lines.add('registry: no dynamic plugins mounted');
      } else {
        for (final entry in entries) {
          lines.add(
            'registry[${entry.id}]: plugin ${entry.pluginId} '
            'generation ${entry.generation} (${entry.origin}, hash '
            '${entry.artifactHash})',
          );
        }
      }
    }
    return ToolResult(lines.join('\n'));
  }

  @override
  List<Command> get commands => [
    Command(
      name: 'plugins',
      description:
          'wasm plugin status; "reload" reattaches the plugin artifact',
      complete: (prefix) async => const [
        'build',
        'reload',
      ].where((word) => word.startsWith(prefix)).toList(),
      handler: (argument) async {
        switch (argument.trim().toLowerCase()) {
          case '' || 'status':
            final status = _manager.status();
            final registry = this.registry;
            if (registry != null) {
              // Awaited: the listing is part of the command's output and
              // must land before the handler returns — a fire-and-forget
              // ride races the terminal.
              final entries = await registry.listPlugins();
              if (entries.isEmpty) {
                _terminal.writeln('registry: no dynamic plugins mounted');
              } else {
                for (final entry in entries) {
                  _terminal.writeln(
                    'registry[${entry.id}]: plugin ${entry.pluginId} '
                    'generation ${entry.generation} (${entry.origin})',
                  );
                }
              }
            }
            _terminal.writeln(
              'plugin ${status.pluginId}: '
              '${status.open ? 'open' : 'closed'} (lease ${_manager.lease ?? '-'})',
            );
            _terminal.writeln(
              'lifecycle=${status.lifecycle} opens=${status.opens} '
              'closes=${status.closes} reloads=${status.reloads} '
              'lastFailure=${status.lastFailure?.name ?? 'none'}',
            );
            final artifact = this.artifact;
            if (artifact != null) {
              _terminal.writeln(
                'artifact: origin=${artifact.origin}'
                '${artifact.hash == null ? '' : ' hash=${artifact.hash}'}'
                '${artifact.builtAt == null ? '' : ' built=${artifact.builtAt}'}',
              );
            }
          case 'build':
            // The compile runs host-side (the session front end runs the
            // local Dart SDK; this component cannot spawn processes).
            // The front end intercepts `/plugins build` there; this
            // reply is the honest fallback when it arrives raw.
            _terminal.writeln(
              'plugins build runs in the front end (it compiles with the '
              'local Dart SDK): run /plugins build <source-dir> from the '
              'terminal session, or tina plugin build <source-dir> from '
              'the shell.',
            );
          case 'reload':
            if (!_manager.isOpen) {
              _terminal.writeln('no wasm plugin attached; nothing to reload');
              return;
            }
            switch (_manager.reload()) {
              case PromptBridgeOk(value: final lease):
                final status = _manager.status();
                _terminal.writeln(
                  'plugin ${status.pluginId} reloaded: fresh store attached '
                  '(lease $lease, lifecycle=${status.lifecycle})',
                );
              case PromptBridgeError(failure: final failure):
                _terminal.writeln('plugin reload failed: ${failure.name}');
            }
          default:
            _terminal.writeln(
              "unknown /plugins argument "
              "(try '', 'status', 'build <source-dir>' or 'reload')",
            );
        }
      },
    ),
  ];
}

/// The hash-keyed consent book over the host's durable store: the WIT
/// `consented`/`remember-consent` functions keep one book between the
/// front end, the host, and the engine ([LocalConsentBook] shape).
final class _PortConsentBook implements LocalConsentBook {
  const _PortConsentBook(this._registry);

  final PluginRegistryPort _registry;

  @override
  bool needsConsent(String hash) => !_registry.consented(artifactHash: hash);

  @override
  void remember(String hash) => _registry.rememberConsent(artifactHash: hash);
}
