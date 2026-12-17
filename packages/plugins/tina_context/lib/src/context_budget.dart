import '../observation.dart' show ContextBudgetUsage;
export '../observation.dart' show ContextBudgetUsage;
import 'dart:convert';

import 'package:tina_engine_2/tina_engine_2.dart';

export 'package:tina_engine_2/tina_engine_2.dart'
    show estimateRequestTokensUtf8;

/// Counts the provider-neutral serialized request. Embedders may substitute a
/// tokenizer; the default is an explicitly approximate UTF-8 bytes / 4 gauge.
typedef ContextTokenCounter = int Function(String serializedRequest);

final estimateContextTokens = estimateRequestTokensUtf8;

String serializeContextRequest(TurnContext context) => jsonEncode({
      'system': context.promptSections.where((s) => s.isNotEmpty).join('\n\n'),
      'messages': [
        for (final message in context.messages) message.toJson(),
        for (final message in context.pendingSessionContext()) message.toJson(),
        for (final message in context.requestTail) message.toJson(),
      ],
      'tools': [
        for (final tool in context.pinnedTools)
          {
            'name': tool.name,
            'description': tool.description,
            'input_schema': tool.inputSchema,
          },
      ],
    });

/// Reminders are ephemeral request instructions, never conversation entries.
/// A downward crossing rearms reminders after the agent reduces its context.
final class ContextBudget {
  ContextBudget({ContextTokenCounter? counter})
      : counter = counter ?? estimateContextTokens;
  final ContextTokenCounter counter;
  ContextBudgetUsage? latestUsage;
  int _band = 0;
  int? _budget, _reserve;

  int count(String serialized) {
    final value = counter(serialized);
    if (value < 0) throw StateError('Negative context token count');
    return value;
  }

  int countMessages(List<Message> messages) =>
      count(jsonEncode([for (final message in messages) message.toJson()]));

  void prepare(TurnContext context,
      {required int budget, required int reserve}) {
    if (budget < 1 || reserve < 0 || reserve >= budget) {
      throw const FormatException(
          'Response reserve must be non-negative and smaller than the context budget.');
    }
    if (_budget != budget || _reserve != reserve) _band = 0;
    _budget = budget;
    _reserve = reserve;
    final input = count(serializeContextRequest(context));
    int bandFor(int input) => input * 100 >= budget * 75
        ? 75
        : input * 100 >= budget * 50
            ? 50
            : input * 100 >= budget * 25
                ? 25
                : 0;
    final band = bandFor(input);
    const urgentText =
        'Context budget URGENT: the estimated request has exhausted the input allowance. '
        'Reduce working context before continuing; preserve the current task and useful evidence.';
    String? reminder;
    if (input + reserve >= budget || band > _band) {
      reminder = input + reserve >= budget
          ? urgentText
          : 'Context budget reminder: estimated input has crossed $band% of the $budget-token budget. '
              'Choose whether to remove, summarize, or offload information you no longer need.';
      context.requestTail.add(_notice(reminder));
    }
    var finalInput =
        reminder == null ? input : count(serializeContextRequest(context));
    if (reminder != null && reminder != urgentText && finalInput + reserve >= budget) {
      context.requestTail[context.requestTail.length - 1] = _notice(urgentText);
      reminder = urgentText;
      finalInput = count(serializeContextRequest(context));
    }
    _band = bandFor(finalInput);
    latestUsage = ContextBudgetUsage(
        inputTokens: finalInput,
        budgetTokens: budget,
        responseReserveTokens: reserve,
        reminder: reminder);
  }

  static Message _notice(String text) =>
      Message(role: Role.user, content: [TextBlock(text)], isSynthetic: true);

  void reset() {
    latestUsage = null;
    _band = 0;
    _budget = _reserve = null;
  }
}
