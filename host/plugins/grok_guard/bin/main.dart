import 'package:tina_grok_guard_component/input_policy.dart';
import 'package:tina_grok_guard_component/src/generated/tina_plugin_probe.dart'
    as wit;
import 'package:tina_grok_guard_component/src/generated/tina_plugin_probe_plugin_component.dart'
    show pluginComponentComponent;
import 'package:wasm_components/wasm_components.dart' show Borrowed, Option, Result;

final class _GrokGuard implements wit.Plugin {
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
  void releasePlugin() {}
}

void main() => pluginComponentComponent((_) => const _GrokGuard());
