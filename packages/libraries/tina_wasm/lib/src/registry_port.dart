/// The dynamic plugin registry seam, as the engine's admin plugin sees it.
///
/// The production implementation ([`WitPluginRegistryPort`], in
/// `wit_registry_port.dart`) rides the `tina:plugin-admin/registry` host
/// import: compile rides the host's trusted compile service (hook-free
/// subprocesses; plugin input is data, never code), load/unload/reload/
/// list drive the host's multi-plugin registry with per-plugin generation
/// counters, and the consent book is the host's durable hash-keyed store.
/// This file stays free of the generated wasm-only bindings so native
/// tests can load the admin plugin; tests fake the port — the fake IS the
/// WIT seam stub, so no test needs a toolchain.
library;

/// One trusted compile the host performed.
final class RegistryCompile {
  const RegistryCompile({required this.artifact, required this.sha256});

  /// Absolute path of the stamped component the host wrote.
  final String artifact;

  /// sha256 of the artifact bytes — the consent key.
  final String sha256;
}

/// One tool a mounted plugin declares (the engine's ToolSchema shape:
/// description + JSON-Schema parameters).
final class RegistryTool {
  const RegistryTool({
    required this.namespacedName,
    required this.name,
    required this.description,
    required this.inputSchema,
  });

  /// The loop-surface name: `<registry-id>__<tool-name>` (collision-proof
  /// across plugins).
  final String namespacedName;
  final String name;
  final String description;
  final String inputSchema;
}

/// One registry entry as `list` reports it.
final class RegistryEntryStatus {
  const RegistryEntryStatus({
    required this.id,
    required this.pluginId,
    required this.generation,
    required this.open,
    required this.origin,
    required this.artifactHash,
  });

  final String id;
  final String pluginId;
  final int generation;
  final bool open;
  final String origin;
  final String artifactHash;
}

/// What the host knows about its compiler add-on — the Dart-to-wasm
/// compiler the standard compile path runs as a separate, downloadable
/// library (`host/crates/tina_dart_compiler`); absent from a default
/// install. The WIT `compiler-install-info` record.
final class RegistryCompilerInstallInfo {
  const RegistryCompilerInstallInfo({
    required this.installed,
    required this.stale,
    required this.tag,
    required this.sizeBytes,
    required this.url,
  });

  /// A library is on disk (verified against the digest baked into the
  /// host, or stale).
  final bool installed;

  /// On disk but not THIS host's add-on (tina updated): the host replaces
  /// it on the next compile without asking.
  final bool stale;

  /// The Dart SDK tag the add-on was built from.
  final String tag;

  /// The download's size (the `.gz`).
  final int sizeBytes;
  final String url;

  /// "~14 MB" for the consent prompt.
  String get sizeDescription {
    if (sizeBytes <= 0) return '';
    return '~${(sizeBytes / (1024 * 1024)).ceil()} MB';
  }
}

/// Why a registry call failed: the WIT error variants, as readable text
/// for tool results.
enum RegistryFailure {
  denied('denied'),
  unavailable('unavailable'),
  failed('failed');

  const RegistryFailure(this.label);
  final String label;
}

/// The outcome of a mount-affecting call.
final class RegistryOutcome {
  const RegistryOutcome.ok() : failure = null;
  const RegistryOutcome.failed(this.failure);

  /// Non-null (with the variant label) when the call failed.
  final RegistryFailure? failure;

  bool get ok => failure == null;
}

/// The seam. One implementation exists in production: the generated host
/// import; tests fake it at exactly this seam.
abstract interface class PluginRegistryPort {
  /// Reserve this catalog entry and the hooks the engine may dispatch.
  void declareBundled({
    required String id,
    required String artifact,
    required bool prompt,
    required bool input,
  });

  /// Null proceeds. A question requests confirmation for this input.
  Future<String?> onInput({required String id, required String text});

  Future<RegistryCompile> compile(String sourceDir);

  /// The consented rare path for non-standard WIT worlds: the caller has
  /// asked the human (humanOnly) before invoking this; the host still
  /// refuses unless it launched with the custom-world flag.
  Future<RegistryCompile> compileCustom(String sourceDir);
  Future<RegistryOutcome> load({
    required String id,
    required String artifact,
    required List<String> grants,
  });
  Future<RegistryOutcome> unload({required String id});
  Future<RegistryOutcome> reload({required String id});
  Future<List<RegistryEntryStatus>> listPlugins();

  /// Every tool the mounted plugins declare (namespaced for the loop).
  Future<List<RegistryTool>> listTools();

  /// Executes a plugin-provided tool by its namespaced loop name.
  /// Returns the tool's text output; errors are tool-level content.
  Future<String> executeTool({
    required String namespacedName,
    required String argsJson,
  });

  /// Runs the plugin's prompt hook (the host mediates into the plugin's
  /// own Store). Throws [PluginBuildViaRegistryException] on the WIT
  /// error variants.
  Future<String> prompt({
    required String id,
    required String sessionId,
    required String model,
  });
  bool consented({required String artifactHash});
  void rememberConsent({required String artifactHash});

  /// The host's compiler add-on: what is installed (never a download).
  Future<RegistryCompilerInstallInfo> compilerInstallInfo();

  /// The consented download, verification and installation of the add-on
  /// (the caller asked the human first unless the info said `stale`).
  /// Throws [PluginBuildViaRegistryException] on the WIT error variants.
  Future<RegistryCompilerInstallInfo> installCompiler();
}

/// A compile the host service refused (denied/unavailable/failed); the
/// label is the WIT error variant, message-shaped for tool results.
final class PluginBuildViaRegistryException implements Exception {
  const PluginBuildViaRegistryException(this.label);
  final String label;

  @override
  String toString() =>
      'the host compile service refused the build '
      '($label)';
}
