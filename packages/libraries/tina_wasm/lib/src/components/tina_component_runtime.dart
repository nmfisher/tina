// ignore_for_file: type=warning
import r'package:wasm_components/wasm_components.dart' as i0;

final class RuntimeInstance {}

/// Execution capability of the trusted application shell.
abstract interface class Runtime {
  /// A component installed alongside the executable. No service grants.
  Future<i0.Result<i0.Owned<RuntimeInstance>, String>> open({
    required String artifact,
  });

  /// The caller selects the export. A missing argument value passes the inert
  /// service borrow required by the base plugin ABI. Returns JSON-encoded WIT data.
  Future<i0.Result<String, String>> invoke({
    required i0.Borrowed<RuntimeInstance> target,
    required String interfaceName,
    required String functionName,
    required List<i0.Option<String>> arguments,
  });
}
