// ignore_for_file: type=warning
import r'package:wasm_components/wasm_components.dart' as i0;

/// Engine-owned service resource. The plugin receives a borrow for one call.
abstract interface class ServiceTypes {}

final class ServiceTypesService {}

/// Factory callable on the engine export. It is not part of the plugin's
/// import capability surface.
abstract interface class ServiceFactory {
  i0.Owned<ServiceTypesService> create();
}

sealed class EngineServiceServiceError {
  const EngineServiceServiceError._();
  const factory EngineServiceServiceError.denied() =
      EngineServiceServiceErrorDenied;
  const factory EngineServiceServiceError.unavailable() =
      EngineServiceServiceErrorUnavailable;
}

final class EngineServiceServiceErrorDenied extends EngineServiceServiceError {
  const EngineServiceServiceErrorDenied() : super._();
}

final class EngineServiceServiceErrorUnavailable
    extends EngineServiceServiceError {
  const EngineServiceServiceErrorUnavailable() : super._();
}

abstract interface class EngineService {
  i0.Result<String, EngineServiceServiceError> call({
    required i0.Borrowed<ServiceTypesService> service,
    required String request,
  });
}

sealed class PluginPluginError {
  const PluginPluginError._();
  const factory PluginPluginError.rejected(String payload) =
      PluginPluginErrorRejected;
  const factory PluginPluginError.failed(String payload) =
      PluginPluginErrorFailed;
  const factory PluginPluginError.service(EngineServiceServiceError payload) =
      PluginPluginErrorService;
}

final class PluginPluginErrorRejected extends PluginPluginError {
  final String payload;
  const PluginPluginErrorRejected(this.payload) : super._();
}

final class PluginPluginErrorFailed extends PluginPluginError {
  final String payload;
  const PluginPluginErrorFailed(this.payload) : super._();
}

final class PluginPluginErrorService extends PluginPluginError {
  final EngineServiceServiceError payload;
  const PluginPluginErrorService(this.payload) : super._();
}

/// Minimal lifecycle-shaped probe surface. This is not the production
/// projection of every AgentPlugin hook.
abstract interface class Plugin {
  i0.Result<String, PluginPluginError> run({
    required i0.Borrowed<ServiceTypesService> service,
    required String input,
  });
  ({String id, String description}) describe();

  /// Additive lifecycle member (v0.1.0 evolution): the host invokes this
  /// exactly once while draining an instance, before its Store is dropped.
  /// Artifacts built before this member exist unload with a host warning.
  /// It takes nothing and returns nothing: teardown signalling only.
  void releasePlugin();
  List<({String name, String description, String inputSchema})> listTools();
  i0.Result<String, PluginPluginError> executeTool({
    required String name,
    required String argsJson,
  });
}

/// The host may send a turn's text to a configured input inspector.
abstract interface class InputInspection {
  /// None proceeds. Some requests one confirmation through the session's approval channel.
  i0.Option<String> onInput({required String text});
}

final class TokenOwnerToken {}

/// Resource owner used by the guest-to-guest round-trip probe.
abstract interface class TokenOwner {
  i0.Owned<TokenOwnerToken> constructorToken({required int value});
  int inspect({required i0.Borrowed<TokenOwnerToken> value});
}

/// A separately compiled component imports the owner's resource type and
/// returns the same owned handle, exercising ownership transfer through the
/// runner's shared Store.
abstract interface class TokenRelay {
  i0.Owned<TokenOwnerToken> relay({required i0.Owned<TokenOwnerToken> value});
}
