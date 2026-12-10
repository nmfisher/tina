import 'package:issue85_plugin_probe/src/generated/tina_plugin_probe.dart'
    as wit;
import 'package:wasm_components/wasm_components.dart' show Result;

/// The probe fixtures exercise run and describe. Other hooks use their defaults.
abstract class ProbePlugin implements wit.Plugin {
  @override
  wit.PluginInputAction onInput({required String text}) =>
      const wit.PluginInputAction.proceed();

  @override
  void releasePlugin() {}

  @override
  List<({String name, String description, String inputSchema})> listTools() =>
      const [];

  @override
  Result<String, wit.PluginPluginError> executeTool({
    required String name,
    required String argsJson,
  }) => const Result.error(wit.PluginPluginError.failed('No tools'));
}
