// ignore_for_file: type=warning
import r'package:wasm_components/wasm_components.dart' as i0;

sealed class RegistryError {
  const RegistryError._();
  const factory RegistryError.denied() = RegistryErrorDenied;
  const factory RegistryError.unavailable() = RegistryErrorUnavailable;
  const factory RegistryError.failed() = RegistryErrorFailed;
}

final class RegistryErrorDenied extends RegistryError {
  const RegistryErrorDenied() : super._();
}

final class RegistryErrorUnavailable extends RegistryError {
  const RegistryErrorUnavailable() : super._();
}

final class RegistryErrorFailed extends RegistryError {
  const RegistryErrorFailed() : super._();
}

/// The trusted session catalog declares its bundled components before mounting
/// plugins. This reserves the id and authorizes hooks without opening the file.
extension type RegistryBundledHooks(int representation) implements int {
  bool get prompt => representation & 0x1 == 0x1;
  RegistryBundledHooks withPrompt(bool value) {
    return RegistryBundledHooks(
      value ? representation | 0x1 : representation & ~0x1,
    );
  }

  bool get input => representation & 0x2 == 0x2;
  RegistryBundledHooks withInput(bool value) {
    return RegistryBundledHooks(
      value ? representation | 0x2 : representation & ~0x2,
    );
  }
}

/// The dynamic multi-plugin layer, offered to the engine component. The
/// boot-time single plugin stays on tina:plugin-host/session untouched;
/// everything here is mountable at runtime.
///
/// compile() rides the host's trusted compile service: the pipeline runs
/// as host-controlled subprocesses with plugin input treated strictly as
/// data — plugin-supplied hook code never executes on the build machine.
abstract interface class Registry {
  /// Compiles a plugin source directory through the trusted service.
  /// Standard worlds (the pinned bindings snapshot) never run witgen;
  /// a non-standard world answers `denied` — the caller may then ask
  /// (humanOnly) and use `compile-custom`.
  Future<i0.Result<({String artifact, String sha256}), RegistryError>> compile({
    required String sourceDir,
  });

  /// The consented rare path: compiles a NON-standard WIT world by
  /// running witgen. Refused (`unavailable`) unless the host launched
  /// with --plugin-compile-allow-custom-wit; the caller must ask the
  /// human first (humanOnly) — the launch flag plus the ask are the
  /// double gate.
  Future<i0.Result<({String artifact, String sha256}), RegistryError>>
  compileCustom({required String sourceDir});

  /// Mounts [artifact] under [id]. [grants] are the canonical capability
  /// strings (plugin-registry design §2) under an enforce-or-fail-closed
  /// contract: 'session.read-context' (context reads) and
  /// 'engine-service-call' (the engine-service call gate) are ENFORCED
  /// here. The keys are tied one way: a read-context plugin also carries
  /// the call authority, because the context broker sits BEHIND the
  /// engine-service import — without call authority the read-context
  /// grant could not deliver its promise. The broker still gates the
  /// requests themselves. 'engine-service-import' is DECLARED (the world
  /// mandates the import, admission pins its shape, and it carries no
  /// callable authority). The 'network', 'filesystem:…' and
  /// 'session-store:…' surfaces have no enforcement plumbing in this
  /// host build: they are REFUSED (`denied`) rather than
  /// accepted-but-ignored, and unknown or malformed strings fail closed
  /// the same way. DEFAULT: a plugin
  /// declaring no grants gets nothing beyond prompt/context.
  Future<i0.Result<void, RegistryError>> load({
    required String id,
    required String artifact,
    required List<String> grants,
  });

  /// Drops the plugin's live lease and its registry entry.
  Future<i0.Result<void, RegistryError>> unload({required String id});

  /// Closes the live lease and re-reads the artifact: a fresh component
  /// instance; this plugin's generation advances by one. In-instance
  /// state not persisted through the artifact is lost.
  Future<i0.Result<void, RegistryError>> reload({required String id});

  /// Every mounted plugin with its live generation.
  Future<
    i0.Result<
      List<
        ({
          String id,
          String pluginId,
          int generation,
          bool open,
          String origin,
          String artifactHash,
        })
      >,
      RegistryError
    >
  >
  listPlugins();

  /// Every tool the mounted plugins declare, namespaced
  /// `<registry-id>__<tool-name>` per entry. The `__` separator is
  /// reserved for the host: registry ids carrying it are refused at
  /// load, so the first `__` always splits id from tool name even when
  /// a tool name itself contains `__`.
  Future<
    i0.Result<
      List<({String name, String description, String inputSchema})>,
      RegistryError
    >
  >
  listTools();

  /// Executes a plugin-provided tool by its NAMESPACED loop name.
  /// args-json is the tool-call arguments object, JSON-encoded. Errors
  /// are tool-level (isError content), never store traps; outputs are
  /// bounded by the engine's 256KB cap.
  Future<i0.Result<String, RegistryError>> executeTool({
    required String namespacedName,
    required String argsJson,
  });

  /// Runs the plugin's prompt hook: the host mediates the call into the
  /// plugin's own Store (session.wit on-prompt's shape, per plugin id).
  /// The lease/lifecycle bookkeeping is the host's; the caller only
  /// names the registry id.
  Future<i0.Result<String, RegistryError>> prompt({
    required String id,
    required String sessionId,
    required String model,
  });

  /// Run a catalog-selected input hook before the engine records a message
  /// for the model. None proceeds; some asks for a one-turn confirmation.
  Future<i0.Result<i0.Option<String>, RegistryError>> onInput({
    required String id,
    required String text,
  });
  i0.Result<void, RegistryError> declareBundled({
    required String id,
    required String artifact,
    required RegistryBundledHooks hooks,
  });

  /// Local-trust consent, hash-keyed (plugin-registry design §9): consent
  /// is asked once per artifact hash and remembered durably by the host.
  bool consented({required String artifactHash});
  void rememberConsent({required String artifactHash});

  /// Cheap (a file digest; never a download): what is installed and what
  /// `install-compiler` would fetch.
  Future<({bool installed, bool stale, String tag, int sizeBytes, String url})>
  compilerInstallInfo();

  /// Downloads, verifies (sha256 against the digest baked into the host;
  /// minisign when the host was built with a key) and decompresses the
  /// add-on, then makes it the compile service's. Fail closed: a mismatch
  /// deletes the download and nothing is installed. The caller asks the
  /// human first (humanOnly) unless `compiler-install-info` said `stale`.
  Future<
    i0.Result<
      ({bool installed, bool stale, String tag, int sizeBytes, String url}),
      RegistryError
    >
  >
  installCompiler();
}
