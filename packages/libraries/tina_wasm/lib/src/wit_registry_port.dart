/// The production [PluginRegistryPort] over the generated
/// `tina:plugin-admin/registry` import. This file (and only this file)
/// touches the generated wasm-only bindings; the admin plugin codes
/// against the seam in `registry_port.dart`, so native tests never load
/// `dart:_wasm` code.
library;

import 'package:wasm_components/wasm_components.dart'
    show ErrorResult, OkResult, Result;

import 'package:tina_wasm/src/components/tina_plugin_admin.dart' as wit;
import 'package:tina_wasm/src/registry_port.dart';

/// The port over the generated host import.
final class WitPluginRegistryPort implements PluginRegistryPort {
  const WitPluginRegistryPort(this._registry);

  final wit.Registry _registry;

  @override
  void declareBundled({
    required String id,
    required String artifact,
    required bool prompt,
    required bool input,
  }) {
    final result = _outcome(_registry.declareBundled(
      id: id,
      artifact: artifact,
      hooks: wit.RegistryBundledHooks(0).withPrompt(prompt).withInput(input),
    ));
    if (!result.ok) {
      throw StateError('Could not declare bundled plugin $id (${result.failure!.label}).');
    }
  }

  @override
  Future<RegistryCompile> compile(String sourceDir) async {
    final result = await _registry.compile(sourceDir: sourceDir);
    return switch (result) {
      OkResult(value: final value) => RegistryCompile(
        artifact: value.artifact,
        sha256: value.sha256,
      ),
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  Future<RegistryCompile> compileCustom(String sourceDir) async {
    final result = await _registry.compileCustom(sourceDir: sourceDir);
    return switch (result) {
      OkResult(value: final value) => RegistryCompile(
        artifact: value.artifact,
        sha256: value.sha256,
      ),
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  Future<RegistryCompilerInstallInfo> compilerInstallInfo() async {
    final info = await _registry.compilerInstallInfo();
    return RegistryCompilerInstallInfo(
      installed: info.installed,
      stale: info.stale,
      tag: info.tag,
      sizeBytes: info.sizeBytes,
      url: info.url,
    );
  }

  @override
  Future<RegistryCompilerInstallInfo> installCompiler() async {
    final result = await _registry.installCompiler();
    return switch (result) {
      OkResult(value: final info) => RegistryCompilerInstallInfo(
        installed: info.installed,
        stale: info.stale,
        tag: info.tag,
        sizeBytes: info.sizeBytes,
        url: info.url,
      ),
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  Future<RegistryOutcome> load({
    required String id,
    required String artifact,
    required List<String> grants,
  }) async {
    final result = await _registry.load(
      id: id,
      artifact: artifact,
      grants: grants,
    );
    return _outcome(result);
  }

  @override
  Future<List<RegistryTool>> listTools() async {
    final result = await _registry.listTools();
    return switch (result) {
      OkResult(value: final tools) => [
        for (final tool in tools)
          RegistryTool(
            namespacedName: tool.name,
            name: tool.name,
            description: tool.description,
            inputSchema: tool.inputSchema,
          ),
      ],
      ErrorResult() => const [],
    };
  }

  @override
  Future<String> executeTool({
    required String namespacedName,
    required String argsJson,
  }) async {
    final result = await _registry.executeTool(
      namespacedName: namespacedName,
      argsJson: argsJson,
    );
    return switch (result) {
      OkResult(value: final output) => output,
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  Future<RegistryOutcome> unload({required String id}) async {
    return _outcome(await _registry.unload(id: id));
  }

  @override
  Future<RegistryOutcome> reload({required String id}) async {
    return _outcome(await _registry.reload(id: id));
  }

  @override
  Future<List<RegistryEntryStatus>> listPlugins() async {
    final result = await _registry.listPlugins();
    return switch (result) {
      OkResult(value: final entries) => [
        for (final entry in entries)
          RegistryEntryStatus(
            id: entry.id,
            pluginId: entry.pluginId,
            generation: entry.generation,
            open: entry.open,
            origin: entry.origin,
            artifactHash: entry.artifactHash,
          ),
      ],
      ErrorResult() => const [],
    };
  }

  @override
  Future<String> prompt({
    required String id,
    required String sessionId,
    required String model,
  }) async {
    final result = await _registry.prompt(
      id: id,
      sessionId: sessionId,
      model: model,
    );
    return switch (result) {
      OkResult(value: final section) => section,
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  Future<String?> onInput({required String id, required String text}) async {
    final result = await _registry.onInput(id: id, text: text);
    return switch (result) {
      OkResult(value: final question) =>
        question.hasValue ? question.requireValue() : null,
      ErrorResult(value: final error) => throw PluginBuildViaRegistryException(
        registryFailureFromWit(error).label,
      ),
    };
  }

  @override
  bool consented({required String artifactHash}) =>
      _registry.consented(artifactHash: artifactHash);

  @override
  void rememberConsent({required String artifactHash}) =>
      _registry.rememberConsent(artifactHash: artifactHash);

  RegistryOutcome _outcome(Result<void, wit.RegistryError> result) =>
      switch (result) {
        OkResult() => const RegistryOutcome.ok(),
        ErrorResult(value: final error) => RegistryOutcome.failed(
          registryFailureFromWit(error),
        ),
      };
}

/// The WIT error variants, mapped onto the seam's failure labels.
RegistryFailure registryFailureFromWit(wit.RegistryError error) =>
    switch (error) {
      wit.RegistryErrorDenied() => RegistryFailure.denied,
      wit.RegistryErrorUnavailable() => RegistryFailure.unavailable,
      wit.RegistryErrorFailed() => RegistryFailure.failed,
    };
