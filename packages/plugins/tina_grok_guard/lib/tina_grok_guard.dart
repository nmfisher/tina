import 'dart:async';

import 'package:tina_engine_2/tina_engine_2.dart';
import 'package:tina_host/tina_host.dart';
import 'package:tina_approvals/tina_approvals.dart';

import 'input_policy.dart';

PluginDefinition<C> grokGuardDefinition<C>({
  GrokGuardPlugin Function(ApprovalRequester)? create,
}) => PluginDefinition.dependingOn<C,
        ApprovalRequester>(GrokGuardPlugin.pluginId,
    dependency: approvalRequester,
    live: true,
    create: (_, approvals) => create?.call(approvals) ?? GrokGuardPlugin(approvals),
    description:
        'Asks for Yes/No confirmation before sending a message containing grok. No cancels the message.');

/// Policy only: the selected approval channel owns the question's UI.
final class GrokGuardPlugin extends AgentPlugin {
  GrokGuardPlugin(this.approvals, {this.inspectInput = grokGuardConfirmation, this.onClose});
  final ApprovalRequester approvals;
  final FutureOr<String?> Function(String) inspectInput;
  final void Function()? onClose;
  @override
  void closeSession() => onClose?.call();

  static const question = grokGuardQuestion;
  @override
  String get id => pluginId;
  static const pluginId = 'tina/grok-guard';

  @override
  Future<void> onInput(TurnContext context) async {
    try {
      final confirmation = await inspectInput(context.input.text);
      if (context.cancelled || confirmation == null) return;
      final decision = await approvals.request(
          operation: 'Send message?',
          target: 'user input',
          reason: confirmation,
          whenCancelled: context.whenCancelled,
          kind: ApprovalKind.confirmation);
      if (decision != ApprovalDecision.allow)
        context.cancel('message declined');
    } catch (_) {
      context.cancel('message confirmation unavailable');
    }
  }
}
