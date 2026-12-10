/// Dart hooks that a plugin package can also export as a Wasm component.
library;

final class ComponentHooks {
  const ComponentHooks({this.onPrompt = _emptyPrompt, this.onInput = _proceed});
  final String Function() onPrompt;
  final InputAction Function(String text) onInput;
}

String _emptyPrompt() => '';
InputAction _proceed(String text) => const Proceed();

/// A change to apply to the current input before the next plugin runs.
sealed class InputAction {
  const InputAction();
}

final class Proceed extends InputAction {
  const Proceed();
}

final class RewriteInput extends InputAction {
  const RewriteInput(this.text);
  final String text;
}

final class CancelInput extends InputAction {
  const CancelInput(this.reason);
  final String reason;
}

final class ConfirmInput extends InputAction {
  const ConfirmInput(
      {required this.operation,
      required this.target,
      required this.reason,
      required this.ifDenied});
  final String operation;
  final String target;
  final String reason;
  final String ifDenied;
}
