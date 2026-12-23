/// A provider as data: identity, base URL, which wire it speaks, the
/// environment variable holding its key, and the model list it serves
/// when the catalogue has nothing to add. One descriptor per provider;
/// one wire implementation per wire — never a class per vendor.
///
/// Deliberately left behind from the old engine: the `builder` closure
/// (construction moves to a top-level factory on [ProviderWires]), the
/// `AuthScheme` enum (every provider here is either a bearer token or a
/// header key — [keyStyle] says which), runtime `authSources` objects
/// (descriptors carry variable names only; resolution remains policy), and the
/// registry service object that held these.
library;

import 'package:tina_core/tina_core.dart';

import 'anthropic_provider.dart';
import 'gemini_provider.dart';
import 'openai_compatible_provider.dart';

/// Which wire implementation a descriptor's turns travel on.
enum ProviderWire {
  /// Anthropic `/v1/messages` — [AnthropicProvider].
  anthropic,

  /// OpenAI `/chat/completions` and its many clones —
  /// [OpenAiCompatibleProvider].
  openAiCompatible,

  /// Google `streamGenerateContent` — [GeminiProvider].
  gemini,
}

/// How the key travels: bearer header or a named key header. Nothing
/// else exists on the wires tina speaks.
enum ProviderKeyStyle { bearer, header }

/// A model a provider serves, as the descriptor states it: the floor the
/// models.dev catalogue can correct, and the fallback when the catalogue
/// is absent or stale. Shape identical to the catalogue's model records.
class ModelInfo {
  /// Fallback for models with no published or configured context limit.
  static const int defaultContextWindow = 256000;

  final String id;
  final String name;

  /// Input context the descriptor promises, in tokens.
  final int contextWindow;

  /// Output ceiling the descriptor promises, in tokens; null when the
  /// provider publishes none.
  final int? maxOutput;
  final bool supportsTools;
  final bool supportsVision;
  const ModelInfo({
    required this.id,
    required this.name,
    required this.contextWindow,
    this.maxOutput,
    this.supportsTools = false,
    this.supportsVision = false,
  });

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'context_window': contextWindow,
        if (maxOutput != null) 'max_output': maxOutput,
        'supports_tools': supportsTools,
        'supports_vision': supportsVision,
      };

  static ModelInfo fromJson(Map<String, dynamic> j) => ModelInfo(
        id: j['id'] as String,
        name: j['name'] as String? ?? j['id'] as String,
        contextWindow:
            (j['context_window'] as num?)?.toInt() ?? defaultContextWindow,
        maxOutput: (j['max_output'] as num?)?.toInt(),
        supportsTools: j['supports_tools'] == true,
        supportsVision: j['supports_vision'] == true,
      );
}

/// One provider descriptor. See the library comment for what was
/// deliberately left behind.
class ProviderDescriptor {
  /// Stable id: what config files and `--provider` spell.
  final String id;

  /// Human name.
  final String name;

  /// Which wire implementation serves the turns.
  final ProviderWire wire;

  /// The base URL every request path is resolved against.
  final String baseUrl;

  /// The environment variable holding the key, read at runtime only.
  final String keyEnvVar;

  /// Additional credential variable names from a cached provider descriptor.
  final List<String> fallbackKeyEnvVars;

  /// How the key travels on the wire.
  final ProviderKeyStyle keyStyle;

  /// The models the provider is known to serve, as a floor for the
  /// catalogue. Keys are model ids.
  final Map<String, ModelInfo> models;

  /// How this endpoint receives structured-output requests, overriding the
  /// [openAiStructuredOutputFor] host default. OpenAI-compatible only;
  /// the Anthropic and Gemini wires ignore it. Null keeps the default.
  final OpenAiStructuredOutput? structuredOutput;

  /// This endpoint accepts a server-side web-search request field: the
  /// provider searches mid-generation and folds the results into its
  /// answer, so the model never sees a tool call for it. OpenAI-compatible
  /// only — the field rides `tools` as a non-function entry and results
  /// stream back as `delta.web_search`. Off everywhere until verified
  /// against the endpoint's own documentation; a custom provider may
  /// enable it by declaring `web_search` in its config table.
  ///
  /// The claim is about the provider's API on the route it was verified
  /// on ([supportsWebSearchOn] resolves it against the route a request
  /// actually takes): a gateway or proxy in front of the provider does not
  /// inherit it. An explicit `web_search` setting is the user's call and
  /// rides regardless — the composition root applies it first.
  final bool supportsWebSearch;

  /// Server-side search on this provider's API is DeepSeek's
  /// `deepseek_web_search` tool entry, not the GLM-shaped `web_search`
  /// one — on the official host and behind a proxy alike. DeepSeek's
  /// chat-completions deserializer accepts `function` tools and that one
  /// variant; the GLM entry is an HTTP 422 there
  /// (`tools[i].type: unknown variant 'web_search', expected 'function'`).
  final bool deepSeekWebSearch;

  /// [supportsWebSearch] for the route [url]: true only where the GLM-shaped
  /// entry is verified — the chat-completions routes of open.bigmodel.cn and
  /// api.z.ai (`/api/paas/v4`; https://docs.z.ai/guides/tools/web_search,
  /// checked 2026-10). Not the coding-plan gateways (`/api/coding/paas/v4`),
  /// whose strict deserializer accepts `function` tools only; not DeepSeek.
  bool supportsWebSearchOn(String url) =>
      wire == ProviderWire.openAiCompatible &&
      supportsWebSearch &&
      webSearchVerifiedOn(url);

  /// This endpoint expects prior assistant reasoning to be sent back on
  /// the assistant message as `reasoning_content` (OpenAI-compatible
  /// only). GLM-5.4 enables "Preserved Thinking" by default on every
  /// endpoint and its docs say missing, truncated or reordered blocks
  /// "may degrade performance or prevent the feature from taking effect"
  /// (https://docs.z.ai/guides/capabilities/thinking-mode, verified
  /// 2026-11). DeepSeek enables it on its official endpoint only.
  bool get passesBackReasoning => passesBackReasoningFor(baseUrl);

  final bool? reasoningPassbackOverride;

  /// Resolve the default against the actual URL, including an environment
  /// override that may route a built-in provider through a gateway.
  bool passesBackReasoningFor(String url) =>
      wire == ProviderWire.openAiCompatible &&
      (reasoningPassbackOverride ?? isOfficialDeepSeekEndpoint(url));

  bool usesDeepSeekMessages(String url) =>
      id == 'deepseek-messages' &&
      wire == ProviderWire.anthropic &&
      isOfficialDeepSeekEndpoint(url) &&
      const {'/anthropic', '/anthropic/'}.contains(Uri.parse(url).path);

  const ProviderDescriptor({
    required this.id,
    required this.name,
    required this.wire,
    required this.baseUrl,
    required this.keyEnvVar,
    this.fallbackKeyEnvVars = const [],
    required this.keyStyle,
    this.models = const {},
    this.structuredOutput,
    this.supportsWebSearch = false,
    this.deepSeekWebSearch = false,
    bool? passesBackReasoning,
  }) : reasoningPassbackOverride = passesBackReasoning;

  /// Construct the wire provider for [model]. The token closure is
  /// required — production passes one reading [keyEnvVar] from the
  /// environment; tests pass a literal without touching any store. The
  /// endpoint is optional: without one the provider fails closed at send
  /// time (the composition root injects `tina_io`'s native client).
  LlmProvider build({
    required String model,
    required String Function() tokenFrom,
    HttpEndpoint? endpoint,
  }) {
    return switch (wire) {
      ProviderWire.anthropic => AnthropicProvider(
          model: model,
          endpoint: endpoint,
          tokenFrom: tokenFrom,
          deepSeekMessages: usesDeepSeekMessages(baseUrl),
        ),
      ProviderWire.openAiCompatible => OpenAiCompatibleProvider(
          model: model,
          baseUrl: baseUrl,
          endpoint: endpoint,
          tokenFrom: tokenFrom,
          structuredOutput: structuredOutput,
          passesBackReasoning: passesBackReasoning,
        ),
      ProviderWire.gemini => GeminiProvider(
          model: model,
          baseUrl: baseUrl,
          endpoint: endpoint,
          tokenFrom: tokenFrom,
        ),
    };
  }

  /// The descriptor's own model list, order-stable.
  List<ModelInfo> get modelList => models.values.toList(growable: false);
}

/// The routes the GLM-shaped server-side `web_search` tool entry
/// (`{'type': 'web_search', 'web_search': {'enable': true}}`) is verified
/// on: the chat-completions endpoints of open.bigmodel.cn and api.z.ai
/// (https://docs.z.ai/guides/tools/web_search, checked 2026-10). Not the
/// coding-plan gateways (`/api/coding/paas/v4`), not DeepSeek (its own
/// entry is `deepseek_web_search`), not anything over plain http.
bool webSearchVerifiedOn(String baseUrl) {
  final uri = Uri.tryParse(baseUrl);
  if (uri == null || uri.scheme != 'https') return false;
  if (!const {'open.bigmodel.cn', 'api.z.ai'}.contains(uri.host)) return false;
  final path = uri.path.replaceAll(RegExp(r'/+$'), '');
  return path == '/api/paas/v4' || path == '/api/paas/v4/chat/completions';
}
