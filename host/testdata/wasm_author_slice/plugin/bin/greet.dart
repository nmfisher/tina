import 'package:wasm_components/wasm_components.dart' show Borrowed, Result;

import 'package:wasm_author_slice_plugin/src/generated/tina_plugin_probe.dart'
    as wit;
import 'package:wasm_author_slice_plugin/src/generated/tina_plugin_probe_plugin_component.dart'
    show pluginComponentComponent;

/// The authoring-slice guest. The probe world's only string-in/string-out
/// member is `run`, so greet rides it: the input IS the name. `describe`
/// names the plugin, and `release-plugin` is implemented in Dart — the
/// host's dispose lifecycle invokes it on unload with no WAT surgery.
final class GreetPlugin implements wit.Plugin {
  const GreetPlugin();

  @override
  Result<String, wit.PluginPluginError> run({
    required Borrowed<wit.ServiceTypesService> service,
    required String input,
  }) {
    // The engine-service borrow stays untouched: greet grants itself no
    // host authority.
    return Result.ok(greeting(input));
  }

  @override
  ({String id, String description}) describe() => (
        id: 'example/greet',
        description:
            'Authored greet plugin (write, compile, load, unload, '
                'recompile, reload).',
      );

  @override
  void releasePlugin() {
    // Teardown signalling only. The host proves the invocation through its
    // release-plugin counter; the Store drops right after this returns.
  }
}

/// The greeting the component serves. The reload step of the slice
/// rewrites this line, rebuilds, and the host must observe the NEW answer
/// on a NEW generation.
String greeting(String name) => 'Hello, $name';

void main() {
  pluginComponentComponent((imports) => const GreetPlugin());
}
