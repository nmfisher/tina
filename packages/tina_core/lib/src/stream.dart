/// Stream events and usage metrics yielded by `LlmProvider.send`.
library;

import 'message.dart';

class TokenUsage {
  /// Input tokens billed at the ordinary uncached rate.
  final int inputTokens;
  final int outputTokens;

  /// Tokens that were stored in the prompt cache on this request (counted
  /// at the cache-write rate). Zero for providers without explicit caching.
  final int cacheCreationInputTokens;

  /// Tokens that were read from the prompt cache on this request (counted
  /// at the cheap cache-read rate). Zero on a cache miss or when caching
  /// is unavailable.
  final int cacheReadInputTokens;

  /// #46: true when the numbers here were APPROXIMATED — a failed transport
  /// attempt whose error carried no usage gets the estimated size of the body
  /// it re-sent — rather than reported by the provider. Estimated usage is
  /// booked via [SpendLedger.recordEstimated] into a separate counter and
  /// shown distinctly ("X measured + Y estimated") so it never masquerades as
  /// measured, but it counts toward the same ceilings so a runaway retry
  /// ladder trips them like real spend. Provider-reported usage never sets
  /// this flag (its default is false).
  final bool estimated;

  const TokenUsage({
    required this.inputTokens,
    required this.outputTokens,
    this.cacheCreationInputTokens = 0,
    this.cacheReadInputTokens = 0,
    this.estimated = false,
  });

  static const zero = TokenUsage(inputTokens: 0, outputTokens: 0);

  TokenUsage operator +(TokenUsage other) => TokenUsage(
        inputTokens: inputTokens + other.inputTokens,
        outputTokens: outputTokens + other.outputTokens,
        cacheCreationInputTokens:
            cacheCreationInputTokens + other.cacheCreationInputTokens,
        cacheReadInputTokens: cacheReadInputTokens + other.cacheReadInputTokens,
      );

  bool get isEmpty =>
      inputTokens == 0 &&
      outputTokens == 0 &&
      cacheCreationInputTokens == 0 &&
      cacheReadInputTokens == 0;
}

sealed class StreamEvent {
  const StreamEvent();
}

class TextDelta extends StreamEvent {
  final String text;
  const TextDelta(this.text);
}

/// Raw provider reasoning for local retention, never answer text.
/// Each wire attempt starts a new block, including retries and pool failover.
sealed class ReasoningEvent extends StreamEvent {
  const ReasoningEvent();
}

class ReasoningDelta extends ReasoningEvent {
  final String text;
  final bool startsBlock;
  const ReasoningDelta(this.text, {this.startsBlock = false});
}

class ReasoningEnd extends ReasoningEvent {
  final bool complete;

  /// The provider's signature over the just-closed thinking block, when
  /// the wire delivers one (Anthropic `signature_delta`). Consumers build
  /// the stored [ReasoningBlock] from this; a block saved without its
  /// signature cannot be sent back.
  final String? signature;
  const ReasoningEnd({this.complete = true, this.signature});
}

/// A status notice emitted mid-stream by the policy layer (retry ladders,
/// pool failover): the send is still alive, but the user should see WHY
/// nothing is happening. Rendered by the consumer as a sink notice — never
/// message content, never transcript text.
class StreamNotice extends StreamEvent {
  final String text;
  const StreamNotice(this.text);
}

class ToolCallStart extends StreamEvent {
  final String id;
  final String name;
  const ToolCallStart({required this.id, required this.name});
}

class MessageComplete extends StreamEvent {
  final List<ContentBlock> content;
  final String stopReason;
  final TokenUsage? usage;
  final CompletionDiagnostics? diagnostics;
  const MessageComplete({
    required this.content,
    required this.stopReason,
    this.usage,
    this.diagnostics,
  });
}

/// Observations about generation, separate from answer content and spend.
/// Reasoning tokens are a subset of output usage, never additional spend.
class CompletionDiagnostics {
  final bool reasoningObserved;
  final int? reasoningTokens;
  final int? outputLimit;
  final String? recoveryHint;
  const CompletionDiagnostics({
    this.reasoningObserved = false,
    this.reasoningTokens,
    this.outputLimit,
    this.recoveryHint,
  });
}

/// A request the model cannot serve because the prompt is larger than its
/// context window — as the provider said so, with the numbers when it
/// gave them. Permanent for this request: no retry budget may spend on
/// it, and "continue" can never work; the session's context is full.
class ContextOverflow {
  const ContextOverflow({this.promptTokens, this.windowTokens});

  /// The prompt's size as the provider counted it, when it said.
  final int? promptTokens;

  /// The window it was measured against, when it said.
  final int? windowTokens;
}

/// The `providerCode` a too-large request carries on its [StreamError]:
/// terminal in every policy — never retried, never failed over.
const contextOverflowCode = 'context_overflow';

final _overflowShapes = <RegExp>[
  // OpenAI: error.code = context_length_exceeded; the message names
  // "maximum context length".
  RegExp(r'context_length_exceeded', caseSensitive: false),
  RegExp(r'maximum context length', caseSensitive: false),
  // Anthropic: "prompt is too long: 215019 tokens > 200000 maximum".
  RegExp(r'prompt is too long', caseSensitive: false),
  // Gemini: "…Token count exceeds the maximum limit of 1048576 tokens
  // per request"; other gateways: "request exceeds the context window".
  RegExp(r'exceeds the (?:context|maximum (?:context|(?:limit of )?[\d,]+ tokens|(?:input )?token))', caseSensitive: false),
  RegExp(r'too many (?:input |prompt )?tokens', caseSensitive: false),
];

/// Throttling, never a context error: a rate statement may also say
/// "exceeds the maximum limit of N tokens" and carry a number that would
/// otherwise be read as a window size. Checked before the overflow shapes.
/// Deliberately does NOT match "too many tokens" on its own — that is
/// also OpenAI's context-overflow wording; only a rate qualifier
/// ("per minute", "rate limit", "quota", "throttled") makes it a limit.
final _rateLimitShapes = [
  RegExp(r'\brate[ _-]?limit', caseSensitive: false),
  RegExp(r'\bthrottl(?:ed|ing)\b', caseSensitive: false),
  RegExp(r'\bper[ _-]?(?:minute|second|min\b|sec\b|day|hour)\b', caseSensitive: false),
  RegExp(r'\bquota\b', caseSensitive: false),
];

final _promptOverWindow = RegExp(r'(\d[\d,]*)\s*(?:tokens?)?\s*>\s*(\d[\d,]*)');
final _requestedOverMax = RegExp(
    r'maximum context length is\s+(\d[\d,]*).*?requested\s+(\d[\d,]*)',
    caseSensitive: false,
    dotAll: true);
final _inputCount = RegExp(r'input token count\s*\(([\d,]+)\)', caseSensitive: false);
final _messageCount = RegExp(r'([\d,]+)\s+in the messages', caseSensitive: false);
final _exceedsLimit = RegExp(r'exceeds the maximum limit of\s+(\d[\d,]*)',
    caseSensitive: false);

int? _num(String? digits) =>
    digits == null ? null : int.tryParse(digits.replaceAll(',', ''));

/// Whether [text] — a provider's error body or status line — says the
/// REQUEST WAS TOO LARGE for the model's context window, and the numbers
/// it named. Liberal in matching (servers word this many ways; the raw
/// text is kept by the caller), strict in what counts: an output-limit
/// error ("max_output", "finish_reason=length") never matches, and
/// neither does a throttling statement (see [rateLimitIn]).
ContextOverflow? contextOverflowIn(String text) {
  if (text.contains('finish_reason=length') ||
      text.contains('output_limit') ||
      text.contains('max_output') ||
      rateLimitIn(text)) {
    return null;
  }
  if (!_overflowShapes.any((shape) => shape.hasMatch(text))) return null;
  final over = _promptOverWindow.firstMatch(text);
  if (over != null) {
    return ContextOverflow(
        promptTokens: _num(over.group(1)), windowTokens: _num(over.group(2)));
  }
  final requested = _requestedOverMax.firstMatch(text);
  if (requested != null) {
    return ContextOverflow(
        promptTokens: _num(_messageCount.firstMatch(text)?.group(1) ?? requested.group(2)),
        windowTokens: _num(requested.group(1)));
  }
  final limit = _exceedsLimit.firstMatch(text);
  return ContextOverflow(promptTokens: _num(_inputCount.firstMatch(text)?.group(1)),
      windowTokens: _num(limit?.group(1)));
}

/// Whether [text] says the request was THROTTLED — a per-minute/per-second
/// rate, a rate limit, a quota — which is a wait-and-retry, never the
/// session ceiling a context overflow is. Shared by the HTTP and framed
/// error classifiers so both agree on what 429-shaped prose means.
bool rateLimitIn(String text) =>
    _rateLimitShapes.any((shape) => shape.hasMatch(text));

/// What the user reads when the context is full: exactly what to do, and
/// the numbers. [promptTokens] null when the provider gave none;
/// [estimated] marks a size tina projected before sending, not one the
/// provider reported. [source] is the raw text — kept, never lost.
String contextOverflowMessage({
  int? promptTokens,
  int? windowTokens,
  bool estimated = false,
  required String source,
}) {
  if (promptTokens != null && windowTokens != null && promptTokens <= windowTokens) {
    return 'The request exceeds the context window of $windowTokens tokens '
        'with $promptTokens input tokens plus the requested output. '
        'Reduce the output limit or shorten the conversation. [$source]';
  }
  final size = promptTokens == null
      ? (estimated ? 'is larger than the window' : 'is too large')
      : 'is ${estimated ? 'projected at about ' : ''}$promptTokens tokens';
  final window = windowTokens == null
      ? ''
      : " and this model's context window is $windowTokens";
  return "The session's context is full: the next request $size$window, "
      'so no request can succeed — continuing cannot work. Start a new '
      'session and carry the task over (a summary or a plan file), or '
      'enable compaction (the tina/auto-compact plugin) so tina '
      'summarizes before the ceiling. [$source]';
}

/// Why a completed response contains no usable answer or tool call. Only a
/// transient empty response should be retried with the same request.
enum EmptyCompletionCause { transient, outputLimit, filtered, reasoningOnly }

/// Shared by pool failover and agent recovery so neither layer hides a
/// terminal stop reason by treating it as a transient empty response.
EmptyCompletionCause? classifyEmptyCompletion(
    List<ContentBlock> content, String? stopReason,
    {bool reasoningObserved = false}) {
  if (!content
      .every((block) => block is TextBlock && block.text.trim().isEmpty)) {
    return null;
  }
  return switch (stopReason) {
    'length' || 'max_tokens' => EmptyCompletionCause.outputLimit,
    'content_filter' || 'refusal' || 'safety' => EmptyCompletionCause.filtered,
    _ => reasoningObserved
        ? EmptyCompletionCause.reasoningOnly
        : EmptyCompletionCause.transient,
  };
}

class StreamError extends StreamEvent {
  final Object error;

  /// Provider business error metadata, distinct from the HTTP status.
  final String? providerCode;
  final String? providerType;
  final bool _requiresUserAction;

  /// Authentication, billing, exhausted quota, or account restrictions that
  /// cannot recover through this turn's retry ladder. Overrides transient
  /// hints, including HTTP 429; HTTP 401/403 always require user action.
  bool get requiresUserAction =>
      _requiresUserAction || statusCode == 401 || statusCode == 403;

  /// The HTTP status the transport failed with, when the error is a non-200
  /// response (null for connection/parse failures). Carried separately from
  /// the humanized [error] text so wrappers (the rate-limit adapter's
  /// adaptive backoff, the policy-layer retry) can react to e.g. 429s
  /// without string-matching.
  final int? statusCode;

  /// A server-supplied `Retry-After` hint parsed off the failed response.
  /// The policy-layer retry prefers it over its local backoff schedule.
  final Duration? retryAfter;

  /// Whether the cause may clear on its own (a dropped socket, a reset
  /// connection, a header timeout) — folded in by providers from
  /// `isTransientException` so the retry layer can re-attempt without
  /// re-throwing the raw exception through the stream.
  final bool transient;

  /// #46 (a): usage the provider reported IN its error response, when it did.
  /// Several providers include a final usage block in 429/5xx bodies or an
  /// `x-…-tokens` header even when they refuse the request — those tokens were
  /// reported as processed (not a billing receipt). Null when the error carried
  /// none: nothing is invented here. The retry ladder books this measured usage for
  /// the failed attempt INSTEAD of an estimate ([estimated] stays false) —
  /// measured beats estimated for the same attempt.
  final TokenUsage? usage;
  const StreamError(this.error,
      {this.statusCode,
      this.retryAfter,
      this.transient = false,
      this.usage,
      this.providerCode,
      this.providerType,
      bool requiresUserAction = false})
      : _requiresUserAction = requiresUserAction;
}
