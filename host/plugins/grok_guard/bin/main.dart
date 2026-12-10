import 'package:tina_grok_guard_component/input_policy.dart';
import 'package:tina_grok_guard_component/src/generated/tina_plugin_probe.dart'
    as wit;
import 'package:tina_grok_guard_component/src/generated/tina_plugin_probe_input_inspector_component.dart'
    show inputInspectorComponentComponent;
import 'package:wasm_components/wasm_components.dart' show Borrowed, Option, Result;

final class _GrokGuard implements wit.Plugin, wit.InputInspection {
  const _GrokGuard();

  @override
  ({String id, String description}) describe() => (
    id: 'tina/grok-guard',
    description: 'Confirms matching messages before sending them.',
  );

  @override
  Option<String> onInput({required String text}) {
    final question = grokGuardConfirmation(text);
    return question == null ? Option.none : Option.some(question);
  }

  @override
  Result<String, wit.PluginPluginError> run({
    required Borrowed<wit.ServiceTypesService> service,
    required String input,
  }) => const Result.ok('');

  @override
  List<({String name, String description, String inputSchema})> listTools() =>
      const [];

  @override
  Result<String, wit.PluginPluginError> executeTool({
    required String name,
    required String argsJson,
  }) => const Result.error(wit.PluginPluginError.failed('No tools'));

  @override
  void releasePlugin() {}
}

void main() => inputInspectorComponentComponent(
    (_) => (unnamedExport3: const _GrokGuard(), unnamedExport4: const _GrokGuard()));
