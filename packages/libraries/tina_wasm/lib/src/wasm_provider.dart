import 'package:tina/src/app_io.dart';
import 'package:tina/src/assembly_config.dart';
import 'package:tina/src/configured_provider.dart';
import 'package:tina_host/tina_host.dart' show ProviderFactory;
import 'package:tina_llm/tina_llm.dart';

/// A user-facing problem reading the trusted launch configuration.
final class WasmConfigurationError implements Exception {
  const WasmConfigurationError(this.message);

  final String message;
}

/// Resolve the endpoint and wire from the same global configuration and
/// offline descriptors the session assembly uses.
ProviderFactory wasmProviderFactory({
  required String configPath,
  required List<ProviderDescriptor> descriptors,
  required Map<String, String> environment,
  required HttpEndpoint Function(String base) endpointFor,
}) {
  final TinaConfigResult result;
  try {
    result = loadTinaConfig(path: configPath, descriptors: descriptors);
  } on FormatException catch (error) {
    throw WasmConfigurationError(error.message);
  }
  if (result is TinaConfigProblem) {
    throw WasmConfigurationError(result.problem);
  }

  // The explicit Wasm gateway override speaks the Anthropic messages API.
  final gateway = environment['TINA_LLM_ENDPOINT']?.trim();
  if (gateway != null && gateway.isNotEmpty) {
    return (model) => AnthropicProvider(
      model: model,
      endpoint: endpointFor(gateway),
      environment: AppIoEnvironmentPort(defaultAppIo()),
    );
  }

  final config = result.config;
  final id =
      config.providerId ??
      (config.providers.length == 1
          ? config.providers.keys.single
          : 'anthropic');
  // During discovery the host removes the selected provider's inline key
  // from the snapshot and passes it in TINA_LLM_TOKEN.
  final env = Map.of(environment);
  final token = env.remove('TINA_LLM_TOKEN');
  final owner = env['TINA_LLM_TOKEN_PROVIDER'];
  if (token != null && token.isNotEmpty && (owner == null || owner == id)) {
    env[id == 'anthropic'
            ? 'TINA_LLM_TOKEN'
            : '${providerEnvPrefix(id)}_AUTH_TOKEN'] =
        token;
  }
  return (model) => configuredProvider(
    config,
    model,
    providerId: id,
    environment: env,
    endpointFor: endpointFor,
  );
}
