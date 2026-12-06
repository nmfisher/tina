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

  @override
  List<({String name, String description, String inputSchema})> listTools() {
    // One tool: echo. Declares the JSON-Schema shape the engine loop
    // shows the model.
    return [
      (
        name: 'echo',
        description: 'Echo the given text back (slice-fixture probe tool).',
        inputSchema:
            '{"type":"object","properties":{"text":{"type":"string"}},'
            '"required":["text"]}',
      ),
    ];
  }

  @override
  Result<String, wit.PluginPluginError> executeTool({
    required String name,
    required String argsJson,
  }) {
    if (name != 'echo') {
      // Not const: the payload interpolates the unknown tool name.
      return Result.error(
          wit.PluginPluginError.failed(
              'greet declares only echo (unknown tool "$name")'));
    }
    final text = _extractTextField(argsJson);
    return Result.ok(text.isEmpty ? '(empty echo)' : 'echo: $text');
  }
}

/// The one string field of a tool-call args object, read without a full
/// JSON parser (the guest keeps to its tiny dependency surface).
String _extractTextField(String argsJson) {
  final marker = '"text"';
  final keyAt = argsJson.indexOf(marker);
  if (keyAt < 0) return '';
  var colon = argsJson.indexOf(':', keyAt + marker.length);
  if (colon < 0) return '';
  colon++;
  while (colon < argsJson.length &&
      (argsJson.codeUnitAt(colon) == 0x20 ||
          argsJson.codeUnitAt(colon) == 0x22)) {
    colon++;
  }
  final end = argsJson.indexOf('"', colon);
  if (end < 0) return '';
  return argsJson.substring(colon, end);
}

/// The greeting the component serves. The reload step of the slice
/// rewrites this line, rebuilds, and the host must observe the NEW answer
/// on a NEW generation.
String greeting(String name) => 'Hello, $name';

void main() {
  pluginComponentComponent((imports) => const GreetPlugin());
}
