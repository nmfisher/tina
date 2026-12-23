/// The two token estimators, side by side.
///
/// Both drive structural decisions, so both must stay honest about being
/// estimates — and both must stay VISIBLY different, because they measure
/// different inputs with different formulas on purpose:
///
/// - [estimateRequestTokensUtf8] is the context budget's gauge: UTF-8
///   bytes / 4, CEIL, over the FULL serialized provider-neutral request —
///   system prompt, every message (JSON-encoded, tool blocks included)
///   and the tool schemas. It decides whether the agent is nudged to edit
///   its working context, so over-reading is the safe direction.
/// - [estimateTranscriptTokensChars] is the compaction trigger:
///   characters / 4, FLOOR, over transcript text only — text blocks,
///   tool-result contents and reasoning, no JSON quoting, no tool
///   schemas. It decides when older history gets summarized, and the
///   threshold is configuration; the estimate only has to be honest
///   about order of magnitude.
///
/// The bytes/chars split is not accidental: a serialized request's byte
/// length is what the provider actually receives, while the transcript
/// gauge is a cheap pass over already-structured messages. Colocating
/// them is the point: a drift — same formula, same input — now shows up
/// as one diff in one file instead of two packages silently diverging.
/// No numbers changed in this extraction; any future unification is a
/// deliberate act with both call sites in view.
library;

import 'dart:convert';

import 'message.dart';
import 'tools.dart';

/// The context budget's default counter: UTF-8 bytes of the serialized
/// request divided by 4, rounded up. Embedders may substitute a real
/// tokenizer ([ContextTokenCounter] in tina_dynamic_context); this default only
/// has to err on the visible side.
int estimateRequestTokensUtf8(String serializedRequest) =>
    (utf8.encode(serializedRequest).length / 4).ceil();

/// The compaction trigger's window gauge: the same serialized request
/// [estimateRequestTokensUtf8] measures — the joined system prompt, every
/// message (tool-call inputs and images included), the tool schemas —
/// wrapped exactly as the provider policy sizes a request before sending
/// it, so the two can never disagree about whether a request fits the
/// window. The provider is the final authority; this is the closest
/// guess tina has without a tokenizer.
///
/// [schema] is a structured-output schema, when one is attached; null
/// for an ordinary request.
int estimateRequestTokensUtf8For({
  required String system,
  required List<Message> messages,
  required List<ToolSchema> tools,
  Map<String, Object?>? schema,
}) =>
    estimateRequestTokensUtf8(jsonEncode([
      system,
      [for (final m in messages) m.toJson()],
      [for (final t in tools) [t.name, t.description, t.inputSchema]],
      if (schema != null) schema,
    ]));

/// The compaction trigger's estimate: transcript characters — text
/// blocks, tool-result contents, reasoning — plus the system prompt,
/// divided by 4, rounded down. Deliberately crude: the threshold is
/// configuration, the estimate only has to be honest about order of
/// magnitude.
int estimateTranscriptTokensChars(String system, List<Message> messages) {
  return (system.length + _transcriptChars(messages)) ~/ 4;
}

/// One transcript message's share of [estimateTranscriptTokensChars],
/// so a caller that walks messages one at a time counts exactly what
/// the whole-transcript estimate counts. Unquoted text, tool results,
/// and reasoning only.
int estimateTranscriptMessageChars(Message m) => _transcriptChars([m]);

int _transcriptChars(List<Message> messages) {
  var chars = 0;
  for (final m in messages) {
    for (final b in m.content) {
      if (b is TextBlock) chars += b.text.length;
      if (b is ToolResultBlock) chars += b.content.length;
    }
    for (final r in m.reasoning) {
      chars += r.text.length;
    }
  }
  return chars;
}
