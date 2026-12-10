import 'package:tina_engine_2/component_hooks.dart';
import 'package:tina_engine_2/tina_engine_2.dart';

import 'tina_approvals.dart';

/// Apply the hook to this turn, using the session's selected approval channel.
Future<void> applyInputAction(InputAction action, TurnContext context,
    ApprovalRequester approvals) async {
  if (context.cancelled) return;
  switch (action) {
    case Proceed():
      return;
    case RewriteInput(:final text):
      context.input = context.input.withText(text);
    case CancelInput(:final reason):
      context.cancel(reason);
    case ConfirmInput():
      final decision = await approvals.request(
        operation: action.operation,
        target: action.target,
        reason: action.reason,
        whenCancelled: context.whenCancelled,
        kind: ApprovalKind.confirmation,
      );
      if (decision != ApprovalDecision.allow) context.cancel(action.ifDenied);
  }
}
