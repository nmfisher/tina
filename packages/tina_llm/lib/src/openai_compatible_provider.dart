/// The OpenAI-compatible wire: one implementation for the thirteen
/// descriptors that speak `/chat/completions` — OpenAI, OpenRouter,
/// Cerebras, DeepSeek, GLM, Grok, Hetzner, LongCat, Mistral, NVIDIA NIM,
/// Novita, and the two Qwen endpoints.
///
/// The request is `{model, stream, messages, tools}` with `system` folded
/// into the message list and tool calls round-tripping as
/// `assistant.tool_calls` / `role:"tool"` messages. Deltas stream as
/// `choices[0].delta`; reasoning-capable servers put hidden text in
/// `delta.reasoning_content`, which maps onto the core's reasoning events.
/// Mistral's reasoning models instead change `delta.content`'s shape — a
/// list of typed chunks (thinking, text) while reasoning and through the
/// transition into the answer — which `applyFrame` reads chunk by chunk.
/// A tool call's arguments may arrive split across chunks, keyed by the
/// call's `index`.
library;

import 'generation_options.dart';
import 'dart:async';
import 'dart:convert';

import 'package:tina_core/tina_core.dart';

import 'anthropic_provider.dart';
import 'streaming.dart';

/// The wire path appended to a descriptor's base URL. Bases ending in a
/// version segment (`…/v1`, `…/v4`, `…/compatible-mode/v1`) take
/// `/chat/completions` directly; bare hosts get `/v1/` inserted.
String chatCompletionsPath(String baseUrl) {
  var b = baseUrl;
  while (b.endsWith('/')) {
    b = b.substring(0, b.length - 1);
  }
  if (RegExp(r'/v\d+$').hasMatch(b)) return '$b/chat/completions';
  return '$b/v1/chat/completions';
}

bool isOfficialDeepSeekEndpoint(String baseUrl) {
  final uri = Uri.tryParse(baseUrl);
  return uri?.scheme == 'https' && uri?.host == 'api.deepseek.com';
}

/// One in-flight tool call: identity plus the argument JSON accumulated
/// so far, keyed by the call's `index` in the builder.
final class _PartialCall {
  String id = '';
  String name = '';
  bool announced = false;
  final StringBuffer args = StringBuffer();
}

/// Accumulates the frames of one chat-completions response into the
/// completion: answer text, reasoning text, tool calls by index, stop
/// reason, and usage. Deltas pass straight through to the caller; this
/// holds only what the final message needs.
final class ChatCompletionsBuilder with WireBuilderState {
  final StringBuffer text = StringBuffer();

  /// Reasoning text, from `delta.reasoning_content` when a server sends it.
  final StringBuffer reasoning = StringBuffer();

  final Map<int, _PartialCall> calls = {};

  /// Server-side web-search results observed in `delta.web_search`,
  /// counted for diagnostics. The results themselves are not retained:
  /// the provider folds them into its own answer text.
  int webSearchResults = 0;

  /// `finish_reason` as the wire sent it, e.g. `tool_calls`, `stop`.
  String? finishReason;

  int? promptTokens;
  int? completionTokens;
  int? promptCacheHitTokens;
  int? promptCacheMissTokens;

  /// A malformed or failed frame's first complaint, to surface as a
  /// stream error.
  String? badFrame;

  /// True once an error frame was seen: the response ended in the
  /// provider's eyes, and no completion may be fabricated after it.
  bool errored = false;

  /// True once the wire said `data: [DONE]`.
  bool sawDone = false;

  /// Apply one SSE data payload. Returns true when it was the `[DONE]`
  /// sentinel or an error frame — this wire's end markers, standing in
  /// for the Anthropic wire's `message_stop`. Unknown shapes are
  /// ignored, never fatal.
  bool applyFrame(Map<String, dynamic> frame, List<StreamEvent> out) {
    if (frame['done'] == true) {
      sawDone = true;
      return true;
    }
    final error = frame['error'];
    if (error is Map<String, dynamic>) {
      // Some servers stream an error envelope instead of a response.
      errored = true;
      final message = error['message'];
      out.add(StreamError(
          'stream error: ${message is String ? message : jsonEncode(error)}'));
      return true;
    }
    final choices = frame['choices'];
    for (final raw in choices is List ? choices : const []) {
      if (raw is! Map<String, dynamic>) continue;
      final index = (raw['index'] as num?)?.toInt() ?? 0;
      if (index != 0) continue; // n>1 is not a tina turn.
      final delta = raw['delta'];
      if (delta is Map<String, dynamic>) {
        void reasoningDelta(String piece) {
          if (piece.isEmpty) return;
          final starts = reasoning.isEmpty;
          reasoning.write(piece);
          out.add(ReasoningDelta(piece, startsBlock: starts));
        }

        void textDelta(String piece) {
          if (piece.isEmpty) return;
          text.write(piece);
          out.add(TextDelta(piece));
        }

        final rc = delta['reasoning_content'];
        if (rc is String) reasoningDelta(rc);
        // Mistral's reasoning models change `delta.content`'s SHAPE
        // mid-response (docs: Reasoning → Streaming): a list holding a
        // ThinkChunk while thinking, then ONE transition list holding
        // the closing ThinkChunk AND the first TextChunk, then plain
        // strings for the rest of the answer. Reading only the string
        // form dropped the thinking and, with it, the first piece of
        // every answer — a chopped reply, and a chopped `{"` that made
        // every classifier decision invalid JSON.
        switch (delta['content']) {
          case final String piece:
            textDelta(piece);
          case final List chunks:
            for (final chunk in chunks) {
              if (chunk is! Map<String, dynamic>) continue;
              switch (chunk['type']) {
                case 'thinking':
                  final inner = chunk['thinking'];
                  if (inner is! List) break;
                  for (final part in inner) {
                    final piece = part is Map<String, dynamic> ? part['text'] : null;
                    if (piece is String) reasoningDelta(piece);
                  }
                case 'text':
                  if (chunk['text'] is String) textDelta(chunk['text'] as String);
                default:
                  break; // citations, images: not transcript content
              }
            }
          default:
            break;
        }
        final searches = delta['web_search'];
        if (searches is List) {
          // Server-side search results, announced by providers like
          // GLM/z.ai: the model never sees a tool call for these, so they
          // are not transcript content. They surface as a notice — why
          // tokens paused — never as message text.
          webSearchResults += searches.length;
          out.add(StreamNotice('web search: ${searches.length} result'
              '${searches.length == 1 ? '' : 's'} from the provider'));
        }
        final toolCalls = delta['tool_calls'];
        if (toolCalls is List) {
          for (final rawCall in toolCalls) {
            if (rawCall is! Map<String, dynamic>) continue;
            final i = (rawCall['index'] as num?)?.toInt() ?? 0;
            final call = calls.putIfAbsent(i, _PartialCall.new);
            final id = rawCall['id'];
            if (id is String && id.isNotEmpty) call.id = id;
            final fn = rawCall['function'];
            if (fn is Map<String, dynamic>) {
              final name = fn['name'];
              if (name is String && name.isNotEmpty) call.name = name;
              final args = fn['arguments'];
              if (args is String) call.args.write(args);
            }
            // Announce the call once, when its identity is complete —
            // argument deltas for an announced call are not new calls.
            if (!call.announced && call.id.isNotEmpty && call.name.isNotEmpty) {
              call.announced = true;
              out.add(ToolCallStart(id: call.id, name: call.name));
            }
          }
        }
      }
      final finish = raw['finish_reason'];
      if (finish is String && finish.isNotEmpty) finishReason = finish;
    }
    final usage = frame['usage'];
    if (usage is Map<String, dynamic>) {
      promptTokens = (usage['prompt_tokens'] as num?)?.toInt() ?? promptTokens;
      completionTokens =
          (usage['completion_tokens'] as num?)?.toInt() ?? completionTokens;
      promptCacheHitTokens =
          (usage['prompt_cache_hit_tokens'] as num?)?.toInt() ??
              promptCacheHitTokens;
      promptCacheMissTokens =
          (usage['prompt_cache_miss_tokens'] as num?)?.toInt() ??
              promptCacheMissTokens;
    }
    return false;
  }

  TokenUsage? get usage {
    if (promptTokens == null &&
        completionTokens == null &&
        promptCacheHitTokens == null &&
        promptCacheMissTokens == null) {
      return null;
    }
    final cached = promptCacheHitTokens ?? 0;
    final uncached = (promptTokens ?? cached) - cached;
    return TokenUsage(
      inputTokens: promptCacheMissTokens ?? (uncached < 0 ? 0 : uncached),
      outputTokens: completionTokens ?? 0,
      cacheReadInputTokens: cached,
    );
  }

  /// [limit]: the output limit this request sent, or null when it omitted
  /// the field (nothing derivable — the server's own default applied).
  StreamError? endError(String model, int? limit) {
    final empty = text.toString().trim().isEmpty && calls.isEmpty;
    final limited = finishReason == 'length' || finishReason == 'max_tokens';
    if (!empty && !limited) return null;
    final filtered =
        finishReason == 'content_filter' || finishReason == 'refusal';
    final cause = limited
        ? 'output_limit'
        : filtered
            ? 'content_filter'
            : reasoning.isNotEmpty
                ? 'reasoning_only'
                : 'empty_completion';
    final explanation = limited
        ? 'reached its output limit before finishing'
        : filtered
            ? 'filtered the response'
            : reasoning.isNotEmpty
                ? 'finished reasoning without an answer or tool call'
                : 'returned an empty response';
    return StreamError(
      '$model $explanation '
      '(finish_reason=${finishReason ?? 'missing'}, DONE=$sawDone, '
      'requested max_output=${limit ?? 'omitted (the server default)'}, '
      'usage input=${promptTokens ?? 'unknown'} output=${completionTokens ?? 'unknown'}, '
      'reasoning chars=${reasoning.length}).'
      '${limited ? ' Increase this provider/model max_output or reduce its reasoning effort.' : ''}',
      providerCode: cause,
      usage: usage,
      requiresUserAction: filtered,
      transient: cause == 'empty_completion' || cause == 'reasoning_only',
    );
  }

  /// The final message, or null when nothing was produced. A tool call
  /// whose argument JSON does not parse becomes a block with
  /// [ToolUseBlock.argumentsParseError] — the core's shape for that case.
  MessageComplete? build() {
    final blocks = <ContentBlock>[];
    if (text.isNotEmpty) blocks.add(TextBlock(text.toString()));
    for (final entry in calls.entries) {
      final call = entry.value;
      var input = const <String, dynamic>{};
      String? parseError;
      if (call.args.isNotEmpty) {
        try {
          final decoded = jsonDecode(call.args.toString());
          if (decoded is Map<String, dynamic>) {
            input = decoded;
          } else {
            parseError = 'tool arguments were ${decoded.runtimeType}';
          }
        } on FormatException catch (e) {
          parseError = 'tool arguments JSON did not parse: ${e.message}';
        }
      }
      blocks.add(ToolUseBlock(
        id: call.id.isEmpty ? 'call_${entry.key}' : call.id,
        name: call.name,
        input: input,
        argumentsParseError: parseError,
      ));
    }
    if (blocks.isEmpty) return null;
    return MessageComplete(
      content: blocks,
      stopReason: finishReason ?? (calls.isNotEmpty ? 'tool_calls' : 'stop'),
      usage: usage,
      diagnostics:
          CompletionDiagnostics(reasoningObserved: reasoning.isNotEmpty),
    );
  }
}

/// The wire's message list, with tool calls and results round-tripped in
/// the wire's own shapes. The core transcript is Anthropic-shaped (the
/// types were copied from it), so this is the translation point:
/// `tool_use` becomes `assistant.tool_calls`, a following `tool_result`
/// becomes a `role:"tool"` message.
///
/// [passesBackReasoning] sends an assistant message's reasoning back as
/// `reasoning_content` on that message — the GLM Preserved Thinking
/// contract (https://docs.z.ai/guides/capabilities/thinking-mode): blocks
/// in their original order, text unmodified. The core keeps reasoning as
/// transcript metadata, so the wire, not the engine, decides whether the
/// endpoint wants it. Only complete blocks travel; a thought the stream
/// cut off mid-block stays local transcript data, as on the Anthropic wire.
List<Map<String, dynamic>> chatCompletionsMessages(List<Message> messages,
    {bool passesBackReasoning = false}) {
  final out = <Map<String, dynamic>>[];
  final pendingImages = <Map<String, dynamic>>[];
  Map<String, dynamic> imagePart(ImageBlock image) => {
        'type': 'image_url',
        'image_url': {'url': 'data:${image.mimeType};base64,${image.data}'},
      };
  void flushImages() {
    if (pendingImages.isEmpty) return;
    out.add({'role': 'user', 'content': List.of(pendingImages)});
    pendingImages.clear();
  }

  for (final m in messages) {
    // Reasoning is private metadata; retain the message's answer/tool blocks.
    if (m.role == Role.user) {
      // A user turn's tool results ARE the tool's answer on this wire.
      for (final b in m.content) {
        if (b is ToolResultBlock) {
          out.add({
            'role': 'tool',
            'tool_call_id': b.toolUseId,
            'content': b.content,
          });
          if (b.images.isNotEmpty) {
            pendingImages.add({
              'type': 'text',
              'text': 'Images from tool result ${b.toolUseId}:'
            });
            pendingImages.addAll(b.images.map(imagePart));
          }
        }
      }
      final rest = [
        for (final b in m.content)
          if (b is TextBlock) b.text,
      ];
      if (rest.isNotEmpty) {
        flushImages();
        out.add({'role': 'user', 'content': rest.join('\n')});
      }
      final images = [
        for (final block in m.content)
          if (block is ImageBlock) block,
      ];
      if (images.isNotEmpty) {
        flushImages();
        out.add({
          'role': 'user',
          'content': [
            {
              'type': 'text',
              'text': 'Images returned by the preceding tool results.'
            },
            for (final image in images)
              {
                'type': 'image_url',
                'image_url': {
                  'url': 'data:${image.mimeType};base64,${image.data}'
                }
              },
          ]
        });
      }
      continue;
    }
    // All tool responses must precede any new user message, even when the
    // caller supplied separate transcript messages for one parallel batch.
    flushImages();
    // Assistant: the model's own words and its calls.
    final toolCalls = <Map<String, dynamic>>[];
    final textParts = <String>[];
    for (final b in m.content) {
      if (b is TextBlock) {
        textParts.add(b.text);
      } else if (b is ToolUseBlock) {
        toolCalls.add({
          'id': b.id,
          'type': 'function',
          'function': {'name': b.name, 'arguments': jsonEncode(b.input)},
        });
      }
    }
    // An endpoint that preserves thinking gets the model's own reasoning
    // back verbatim, in block order; everywhere else it stays metadata.
    final reasoningText = passesBackReasoning
        ? [
            for (final r in m.reasoning)
              if (r.complete && r.text.isNotEmpty) r.text,
          ].join('\n')
        : '';
    if (toolCalls.isNotEmpty) {
      out.add({
        'role': 'assistant',
        if (textParts.isNotEmpty) 'content': textParts.join('\n'),
        'tool_calls': toolCalls,
        if (reasoningText.isNotEmpty) 'reasoning_content': reasoningText,
      });
    } else if (textParts.isNotEmpty || reasoningText.isNotEmpty) {
      out.add({
        'role': 'assistant',
        if (textParts.isNotEmpty) 'content': textParts.join('\n'),
        if (reasoningText.isNotEmpty) 'reasoning_content': reasoningText,
      });
    }
  }
  flushImages();
  return out;
}

/// The full request body for a chat-completions call. The system prompt
/// rides at the head of the message list — this wire has no system field
/// of its own.
Map<String, dynamic> chatCompletionsBody({
  required String model,
  required String system,
  required List<Message> messages,
  required List<ToolSchema> tools,
  int maxOutputTokens = 8192,
  bool passesBackReasoning = false,
}) {
  final rest = chatCompletionsMessages(messages,
      passesBackReasoning: passesBackReasoning);
  return {
    'model': model,
    'stream': true,
    'max_tokens': maxOutputTokens,
    'messages': [
      if (system.isNotEmpty) {'role': 'system', 'content': system},
      ...rest,
    ],
    if (tools.isNotEmpty)
      'tools': [
        for (final t in tools)
          {
            'type': 'function',
            'function': {
              'name': t.name,
              'description': t.description,
              'parameters': t.inputSchema,
            },
          },
      ],
  };
}

/// One OpenAI-compatible endpoint: bearer token from the environment,
/// chat-completions over the injected HTTP seam, SSE in, core events out.
enum OpenAiStructuredOutput { jsonSchema, jsonObject }

/// Strict `json_schema` is the exception, not the rule: the compatible-wire
/// ecosystem clones chat-completions without agreeing on schema enforcement,
/// so an unknown endpoint that receives `{"type": "json_schema", "strict":
/// true}` loses structured output entirely — the request errors, the verdict
/// never arrives, and the user silently falls back to manual approval. The
/// loose request merely produces an off-schema answer, which the caller
/// validates and retries once; a wrong verdict surfaces as an ordinary
/// approval question. Default loose, and promote an endpoint to strict only
/// after its schema support has been verified.
OpenAiStructuredOutput openAiStructuredOutputFor(String baseUrl) {
  final host = Uri.parse(baseUrl).host.toLowerCase();
  return _verifiedJsonSchemaHosts.any((pattern) =>
          host == pattern || host.endsWith('.$pattern'))
      ? OpenAiStructuredOutput.jsonSchema
      : OpenAiStructuredOutput.jsonObject;
}

/// Hosts verified to accept `response_format: {"type": "json_schema",
/// "strict": true}`. One entry per verified endpoint, with what was checked.
/// Everything else gets `json_object`; a host can also be pinned per
/// provider via its descriptor's [ProviderDescriptor.structuredOutput].
const _verifiedJsonSchemaHosts = <String>[
  // OpenAI: documented and observed on chat completions (2026-10).
  'api.openai.com',
];

final class OpenAiCompatibleProvider extends LlmProvider
    implements StructuredOutputProvider, PrefixCompactionProvider {
  OpenAiCompatibleProvider({
    required String model,
    required this.baseUrl,
    required String Function() tokenFrom,
    HttpEndpoint? endpoint,
    this.stallTimeout = const Duration(seconds: 300),
    this.generation = const GenerationOptions(),
    OpenAiStructuredOutput? structuredOutput,
    bool? passesBackReasoning,
    this.deepSeekWebSearch = false,
  })  : _endpoint = endpoint,
        passesBackReasoning =
            passesBackReasoning ?? isOfficialDeepSeekEndpoint(baseUrl),
        structuredOutput =
            structuredOutput ?? openAiStructuredOutputFor(baseUrl),
        _tokenFrom = tokenFrom,
        super(model);

  /// The descriptor's base URL, e.g. `https://api.openai.com/v1`. The
  /// chat-completions path is resolved against it per send.
  final String baseUrl;

  /// The route speaks DeepSeek's API (the composition root sets this from
  /// the provider's descriptor): server-side search is the
  /// `deepseek_web_search` entry and the GLM-shaped `web_search` one never
  /// rides — also behind a proxy that hides the official host. The other
  /// DeepSeek behaviors below stay keyed on the official host.
  final bool deepSeekWebSearch;

  final HttpEndpoint? _endpoint;
  final String Function() _tokenFrom;
  final Duration stallTimeout;
  final GenerationOptions generation;

  /// JSON-only endpoints constrain syntax, not the schema. The caller still
  /// supplies its schema in the prompt and validates the answer.
  final OpenAiStructuredOutput structuredOutput;

  /// Send prior assistant reasoning back as `reasoning_content` where the
  /// endpoint requires it. DeepSeek requires it for thinking with tools.
  final bool passesBackReasoning;

  bool get _deepSeekWebSearch => generation.webSearch &&
      generation.reasoningEffort != 'none' &&
      const {'deepseek-flash', 'deepseek-v4-flash', 'deepseek-v4-flash-vision-exp'}
          .contains(model);

  /// DeepSeek includes client tool schemas in its cached prefix. The summary
  /// consumer handles tool call attempts locally so the request can preserve
  /// both the schemas and the normal tool choice.
  @override
  bool get canReuseCompactionPrefix =>
      isOfficialDeepSeekEndpoint(baseUrl) && !_deepSeekWebSearch;

  @override
  Stream<StreamEvent>? sendCompactionWithPrefix({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) =>
      canReuseCompactionPrefix
          ? send(system: system, messages: messages, tools: tools)
          : null;

  @override
  void close() {
    _endpoint?.close();
  }

  @override
  Stream<StreamEvent> send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) =>
      _send(system: system, messages: messages, tools: tools);

  @override
  Stream<StreamEvent> sendStructured({
    required String system,
    required List<Message> messages,
    required JsonOutputSchema output,
  }) =>
      _send(
          system: system, messages: messages, tools: const [], output: output);

  Stream<StreamEvent> _send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
    JsonOutputSchema? output,
  }) async* {
    final token = _tokenFrom();
    if (token.isEmpty) {
      // Fail closed before any request: a keyless call can only 401.
      yield const StreamError(
          'no API token: set the provider key environment variable '
          '(see the provider list)');
      return;
    }
    final endpoint = _endpoint;
    if (endpoint == null) {
      // Fail closed: the composition root must inject the HTTP port.
      yield const StreamError(
          'no HTTP endpoint: the composition root must inject one '
          '(natively tina_io\'s IoHttpEndpoint)');
      return;
    }
    // The output limit as THIS request sends it (fitted to the room the
    // prompt leaves; null: omitted, the server's default) — the same
    // number the end-of-stream diagnosis names.
    int? outputTokens;
    final HttpResponse response;
    try {
      final deepSeek = isOfficialDeepSeekEndpoint(baseUrl);
      // Search follows the API the route speaks, not only the official
      // host: a DeepSeek route behind a proxy with web search on gets the
      // DeepSeek entry, never the GLM-shaped one (a 422 there).
      final deepSeekApi = deepSeek || deepSeekWebSearch;
      final deepSeekThinking = deepSeek && generation.reasoningEffort != 'none';
      final nativeSearch = deepSeekApi && _deepSeekWebSearch;
      final body = chatCompletionsBody(
        model: model,
        system: output != null &&
                structuredOutput == OpenAiStructuredOutput.jsonObject
            ? '$system\nReturn JSON matching this schema: ${jsonEncode(output.schema)}'
            : system,
        messages: messages,
        tools: tools,
        passesBackReasoning: passesBackReasoning &&
            (!deepSeek ||
                (deepSeekThinking &&
                    (tools.isNotEmpty || nativeSearch))),
      );
      if (nativeSearch) {
        body['tools'] = [
          ...?body['tools'] as List<dynamic>?,
          {'type': 'deepseek_web_search'},
        ];
      }
      if (deepSeek && !deepSeekThinking) {
        body['thinking'] = {'type': 'disabled'};
      }
      if (output != null) {
        body['response_format'] = switch (structuredOutput) {
          OpenAiStructuredOutput.jsonSchema => {
              'type': 'json_schema',
              'json_schema': {
                'name': output.name,
                'strict': true,
                'schema': output.schema
              },
            },
          OpenAiStructuredOutput.jsonObject => {'type': 'json_object'},
        };
      }
      // Last, over the body as it goes out: the schema counts as prompt.
      outputTokens = generation.outputTokensFor(body);
      final request =
          generation.openAi(body, includeLegacyWebSearch: !deepSeekApi);
      if (deepSeek && !deepSeekThinking) request.remove('reasoning_effort');
      response = await endpoint.post(
        chatCompletionsPath(baseUrl),
        headers: {
          'content-type': 'application/json',
          'accept': 'text/event-stream',
          'authorization': 'Bearer $token',
        },
        body: encodeBody(request),
      );
    } catch (e) {
      yield StreamError('request failed: transport error ($e)');
      return;
    }
    if (response.statusCode != 200) {
      yield await _httpError(response);
      return;
    }
    yield* pumpSse(
      response.body,
      WireProtocol(
        buildBuilder: ChatCompletionsBuilder.new,
        apply: (b, frame, out) =>
            (b as ChatCompletionsBuilder).applyFrame(frame, out),
        endError: (b) => (b as ChatCompletionsBuilder)
            .endError(model, outputTokens),
        build: (b) {
          final builder = b as ChatCompletionsBuilder;
          // No `[DONE]`, no completion: the wire's own end marker is the
          // only proof the response finished on the server's terms.
          return builder.sawDone ? builder.build() : null;
        },
      ),
      stallTimeout: stallTimeout,
    );
  }

  Future<StreamError> _httpError(HttpResponse response) async {
    final text = await response.body
        .transform(utf8.decoder)
        .fold(StringBuffer(), (b, c) => b..write(c))
        .then((b) => b.toString());
    var message = 'HTTP ${response.statusCode}';
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map<String, dynamic>) {
        final err = decoded['error'];
        if (err is Map<String, dynamic> && err['message'] is String) {
          message = '$message: ${err['message']}';
        } else if (decoded['message'] is String) {
          message = '$message: ${decoded['message']}';
        }
      }
    } catch (_) {
      // Non-JSON error body: the status line alone is the message.
    }
    return StreamError(
      message.length > 500 ? '${message.substring(0, 500)}…' : message,
      statusCode: response.statusCode,
      requiresUserAction:
          response.statusCode == 401 || response.statusCode == 403,
      providerCode: response.statusCode == 429 ? 'rate_limited' : null,
      retryAfter: retryAfter(response.headers),
    );
  }
}
