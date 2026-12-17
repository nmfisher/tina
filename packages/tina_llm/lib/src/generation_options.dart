import 'dart:convert';
import 'dart:math' as math;

import 'package:tina_core/tina_core.dart';

/// Explicit generation settings. Omitted reasoning settings preserve the
/// endpoint's defaults; each wire maps them to its own request vocabulary.
///
/// The output limit is RESOLVED by the composition root (one derivation
/// for the wire and the Generation panel) and, when it was derived from the
/// catalogue, fitted here, per request, to the room the prompt leaves in the
/// model's context window:
///
///     sent = min(limit, context_window − estimated_input), floor 1024
///
/// The input estimate is the context budget's gauge over the serialized
/// request ([estimateRequestTokensUtf8]: UTF-8 bytes / 4, rounded up — the
/// safe direction for this decision). An explicit limit (a per-provider
/// `max_output`; [fitOutputToContext] false) is sent as set, never capped
/// or fitted. A null [maxOutputTokens] means nothing was derivable: the
/// OpenAI-compatible and Gemini wires then OMIT the field, because the
/// server's default beats any guess; the Anthropic wire, whose protocol
/// requires `max_tokens`, sends [anthropicFallbackOutputTokens]. No wire
/// invents a number otherwise — the 8 192 this class used to default to
/// is what a discovered model with a 1 048 560 limit got on the wire while
/// the panel showed "Automatic (1,048,560)".
final class GenerationOptions {
  const GenerationOptions(
      {this.maxOutputTokens,
      this.fitOutputToContext = false,
      this.contextWindow,
      this.reasoningEffort,
      this.thinkingBudget,
      this.webSearch = false,
      this.openAiOutputField = 'max_tokens'});

  /// The ceiling a catalogue output limit is held to before fitting. The
  /// catalogue's number is what the model CAN emit, not what one reply
  /// should reserve (opencode's rule).
  static const int catalogueOutputCap = 256000;

  /// What a wire that must send an output limit sends when none was
  /// derivable: generous enough not to truncate an answer, small enough
  /// for every Anthropic model's output ceiling to accept it.
  static const int anthropicFallbackOutputTokens = 32000;

  /// A fitted limit never goes below this, whatever the prompt leaves.
  static const int minOutputTokens = 1024;

  /// The output limit this request starts from: an explicit setting as
  /// set, or the catalogue's limit already capped at
  /// [catalogueOutputCap]. Null: nothing was derivable.
  final int? maxOutputTokens;

  /// Whether [maxOutputTokens] is a derived limit to fit to the room the
  /// prompt leaves in [contextWindow]. False for an explicit setting.
  final bool fitOutputToContext;

  /// The model's context window, in tokens (the catalogue's `limit.context`
  /// or the models.dev default); null disables the fitting.
  final int? contextWindow;

  final String? reasoningEffort;
  final int? thinkingBudget;

  /// Server-side web search: the provider searches mid-generation and
  /// folds results into its answer. Only meaningful on wires that have a
  /// request field for it ([openAi] appends a `web_search` entry to
  /// `tools`; [anthropic] and [gemini] ignore it — their descriptors
  /// never set the capability).
  final bool webSearch;
  final String openAiOutputField;

  /// The output limit to send with [request], or null to omit it. The
  /// request is the body as it goes out minus its output field, so the
  /// field's own digits never count against the prompt.
  int? outputTokensFor(Map<String, dynamic> request) {
    final limit = maxOutputTokens;
    if (limit == null || !fitOutputToContext) return limit;
    final context = contextWindow;
    if (context == null) return limit;
    final room =
        context - estimateRequestTokensUtf8(jsonEncode(_withoutLimit(request)));
    return room >= limit ? limit : math.max(minOutputTokens, room);
  }

  /// [request] minus its output-limit field — `max_tokens`, the OpenAI
  /// field, or Gemini's `generationConfig.maxOutputTokens` — and nothing
  /// else: every other byte the server receives counts.
  Map<String, dynamic> _withoutLimit(Map<String, dynamic> request) {
    final out = {
      for (final entry in request.entries)
        if (entry.key != 'max_tokens' && entry.key != openAiOutputField)
          entry.key: entry.value,
    };
    final config = out['generationConfig'];
    if (config is Map<String, dynamic> && config.containsKey('maxOutputTokens')) {
      out['generationConfig'] = {...config}..remove('maxOutputTokens');
    }
    return out;
  }

  Map<String, dynamic> anthropic(Map<String, dynamic> body,
      {bool deepSeekMessages = false}) => {
        ..._withoutLimit(body),
        // The protocol requires the field: the fitted limit, else the
        // fallback — never a hardcoded default standing in for a catalogue.
        'max_tokens':
            outputTokensFor(body) ?? anthropicFallbackOutputTokens,
        if (reasoningEffort != null && reasoningEffort != 'none')
          // Merged, not replaced: a structured-output `format` rides the
          // same object.
          'output_config': {
            ...?body['output_config'] as Map<String, dynamic>?,
            'effort': reasoningEffort,
          },
        if (deepSeekMessages && (reasoningEffort != null || thinkingBudget != null))
          'thinking': {
            'type': reasoningEffort == 'none' || thinkingBudget == 0
                ? 'disabled' : 'enabled',
          },
        if (!deepSeekMessages && thinkingBudget != null)
          'thinking': thinkingBudget == 0
              ? {'type': 'disabled'}
              : {'type': 'enabled', 'budget_tokens': thinkingBudget},
        if (!deepSeekMessages && thinkingBudget == null && reasoningEffort != null)
          'thinking': {
            'type': reasoningEffort == 'none' ? 'disabled' : 'adaptive'
          },
      };

  /// The OpenAI-compatible chat-completions body. With no derivable limit
  /// the field is omitted: the server's default is better than any guess.
  Map<String, dynamic> openAi(Map<String, dynamic> body,
      {bool includeLegacyWebSearch = true}) {
    final stripped = _withoutLimit(body);
    final limit = outputTokensFor(body);
    return {
      ...stripped,
      if (limit != null) openAiOutputField: limit,
      if (reasoningEffort != null) 'reasoning_effort': reasoningEffort,
      // The server-side search rides `tools` beside the function tools
      // (GLM/z.ai shape): a non-function entry the server itself
      // answers, never a tool call the model sees. `tools` may be
      // absent — `chatCompletionsBody` emits it only when function
      // tools exist.
      if (webSearch && includeLegacyWebSearch)
        'tools': [
          ...?body['tools'] as List<dynamic>?,
          {
            'type': 'web_search',
            'web_search': {'enable': true},
          },
        ],
    };
  }

  Map<String, dynamic> gemini(Map<String, dynamic> body) {
    final limit = outputTokensFor(body);
    return {
      ...body,
      'generationConfig': {
        // The limit is written here alone: geminiBody carries none.
        ...?body['generationConfig'] as Map<String, dynamic>?,
        if (limit != null) 'maxOutputTokens': limit,
        if (thinkingBudget != null || reasoningEffort != null)
          'thinkingConfig': {
            if (thinkingBudget != null) 'thinkingBudget': thinkingBudget,
            if (thinkingBudget == null && reasoningEffort != null)
              'thinkingLevel': reasoningEffort!.toUpperCase(),
          },
      },
    };
  }
}
