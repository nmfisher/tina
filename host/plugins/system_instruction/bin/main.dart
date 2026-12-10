import 'package:tina_system_instruction_component/instruction_text.dart';
import 'package:wasm_components/wasm_components.dart' show Borrowed, Result;

import 'package:tina_system_instruction_component/src/generated/tina_plugin_probe.dart'
    as wit;
import 'package:tina_system_instruction_component/src/generated/tina_plugin_probe_plugin_component.dart'
    show pluginComponentComponent;

class _SystemInstruction implements wit.Plugin {
  const _SystemInstruction();

  @override
  ({String id, String description}) describe() => (
    id: 'tina/system-instruction',
    description: 'Supplies the agent identity and base instructions.',
  );

  @override
  Result<String, wit.PluginPluginError> run({
    required Borrowed<wit.ServiceTypesService> service,
    required String input,
  }) => const Result.ok(systemInstructionText);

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

void main() => pluginComponentComponent((_) => const _SystemInstruction());
