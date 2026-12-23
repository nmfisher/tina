import 'package:tina_llm/tina_llm.dart';

/// Legacy-compatible provider settings. Credentials are never part of labels.
final class ProviderSettings {
  const ProviderSettings(
      {this.members = const [],
      this.requestsPerMinute,
      this.minIntervalMs,
      this.maxOutput,
      this.reasoningEffort,
      this.thinkingBudget,
      this.outputTokenField,
      this.structuredOutput,
      this.webSearch,
      this.reasoningPassback,
      this.name,
      this.baseUrl,
      this.wire,
      this.apiKey,
      this.authToken,
      this.models,
      this.contextWindows = const {},
      this.stallTimeoutSeconds,
      this.disabledModels = const {}});
  final String? name, baseUrl, apiKey, authToken;
  final ProviderWire? wire;
  final Map<String, ModelInfo>? models;

  /// Explicit context limits, in tokens, keyed by model ID.
  final Map<String, int> contextWindows;

  /// The streaming stall watchdog, in seconds (commit 32): the silence
  /// tolerance before a stream is declared stalled. Null uses the
  /// provider default (300s) — long, because providers that do not
  /// stream reasoning tokens can think silently for minutes.
  final int? stallTimeoutSeconds;
  final Set<String> disabledModels;
  final List<String> members;
  final int? requestsPerMinute, minIntervalMs, maxOutput, thinkingBudget;
  final String? reasoningEffort, outputTokenField;
  final OpenAiStructuredOutput? structuredOutput;

  /// Server-side web search. Tri-state: null inherits the built-in
  /// descriptor's verified default; true/false override it.
  final bool? webSearch;

  /// Prior assistant reasoning sent back as `reasoning_content`
  /// (OpenAI-compatible wire; GLM Preserved Thinking). Tri-state like
  /// [webSearch]: null inherits the built-in descriptor, true/false
  /// override it.
  final bool? reasoningPassback;

  factory ProviderSettings.parse(String id, Map<String, dynamic> values) {
    String? string(String key) {
      final value = values[key];
      if (value != null && value is! String) {
        throw FormatException('providers.$id.$key must be a string');
      }
      if ((key == 'api_key' || key == 'auth_token') &&
          value is String &&
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
        throw FormatException(
            'providers.$id.$key must not contain control characters');
      }
      return value as String?;
    }

    List<String>? strings(String key) {
      final value = values[key];
      if (value == null) return null;
      if (value is! List || value.any((v) => v is! String)) {
        throw FormatException('providers.$id.$key must be an array of strings');
      }
      return value.cast<String>();
    }

    final rawWire = string('wire');
    final wire = switch (rawWire) {
      null => null,
      'anthropic' => ProviderWire.anthropic,
      'openai' => ProviderWire.openAiCompatible,
      'gemini' => ProviderWire.gemini,
      _ => throw FormatException(
          'providers.$id.wire must be anthropic, openai or gemini'),
    };
    final base = string('base_url');
    if (base != null) {
      final uri = Uri.tryParse(base);
      if (uri == null ||
          !['http', 'https'].contains(uri.scheme) ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty ||
          uri.hasQuery ||
          uri.hasFragment) {
        throw FormatException(
            'providers.$id.base_url must be an HTTP(S) URL without credentials, query or fragment');
      }
    }
    final rawWindows = values['context_windows'];
    final contextWindows = <String, int>{};
    if (rawWindows != null) {
      if (rawWindows is! Map) {
        throw FormatException('providers.$id.context_windows must be a table');
      }
      for (final entry in rawWindows.entries) {
        final model = entry.key;
        final window = entry.value;
        if (model is! String ||
            model.trim().isEmpty ||
            window is! int ||
            window <= 0) {
          throw FormatException(
              'providers.$id.context_windows must map model IDs to positive integers');
        }
        contextWindows[model] = window;
      }
    }
    final specs = strings('models');
    final models = specs == null ? null : <String, ModelInfo>{};
    for (final spec in specs ?? <String>[]) {
      final bar = spec.indexOf('|');
      final model = (bar < 0 ? spec : spec.substring(0, bar)).trim();
      final label = bar < 0 ? model : spec.substring(bar + 1).trim();
      if (model.isEmpty || models!.containsKey(model)) {
        throw FormatException(
            'providers.$id.models contains an empty or duplicate model ID');
      }
      models[model] = ModelInfo(
          id: model,
          name: label.isEmpty ? model : label,
          contextWindow: contextWindows[model] ?? ModelInfo.defaultContextWindow,
          supportsTools: true);
    }
    int? integer(String key, {bool positive = false}) {
      final value = values[key];
      if (value != null && (value is! int || value < (positive ? 1 : 0)))
        throw FormatException(
            'providers.$id.$key must be a ${positive ? 'positive' : 'nonnegative'} integer');
      return value as int?;
    }

    final members = strings('members') ?? const <String>[];
    if (members.toSet().length != members.length ||
        members.any((m) => m.trim().isEmpty))
      throw FormatException(
          'providers.$id.members contains an empty or duplicate member');
    final outputField = string('output_token_field');
    if (outputField != null &&
        !['max_tokens', 'max_completion_tokens'].contains(outputField))
      throw FormatException(
          'providers.$id.output_token_field must be max_tokens or max_completion_tokens');
    final rawStructured = string('structured_output');
    final structuredOutput = switch (rawStructured) {
      null => null,
      'json_object' => OpenAiStructuredOutput.jsonObject,
      'json_schema' => OpenAiStructuredOutput.jsonSchema,
      _ => throw FormatException(
          'providers.$id.structured_output must be json_object or json_schema'),
    };
    final rawWebSearch = values['web_search'];
    if (rawWebSearch != null && rawWebSearch is! bool) {
      throw FormatException('providers.$id.web_search must be true or false');
    }
    final rawPassback = values['reasoning_passback'];
    if (rawPassback != null && rawPassback is! bool) {
      throw FormatException(
          'providers.$id.reasoning_passback must be true or false');
    }
    // Bad values fall back to the default instead of rejecting the
    // config: the watchdog must never be why a session refuses to boot
    // (the stall knob is live-quality, not correctness).
    final rawStall = values['stall_timeout'];
    final stallTimeoutSeconds =
        rawStall is int && rawStall > 0 ? rawStall : null;
    return ProviderSettings(
        members: members,
        requestsPerMinute: integer('requests_per_minute'),
        minIntervalMs: integer('min_request_interval_ms'),
        maxOutput: integer('max_output', positive: true),
        reasoningEffort: string('reasoning_effort'),
        thinkingBudget: integer('thinking_budget'),
        outputTokenField: outputField,
        structuredOutput: structuredOutput,
        webSearch: rawWebSearch as bool?,
        reasoningPassback: rawPassback as bool?,
        name: string('name'),
        baseUrl: base,
        wire: wire,
        apiKey: string('api_key'),
        authToken: string('auth_token'),
        models: models,
        contextWindows: contextWindows,
        stallTimeoutSeconds: stallTimeoutSeconds,
        disabledModels: (strings('disabled_models') ?? []).toSet());
  }

  ProviderDescriptor descriptor(String id, ProviderDescriptor? builtin) {
    if (members.isNotEmpty)
      return ProviderDescriptor(
          id: id,
          name: name ?? id,
          wire: ProviderWire.openAiCompatible,
          baseUrl: '',
          keyEnvVar: '',
          keyStyle: ProviderKeyStyle.bearer,
          structuredOutput: structuredOutput,
          // A custom provider declaring web_search / reasoning_passback
          // claims the endpoint accepts it — the same self-declaration as
          // its base_url.
          supportsWebSearch: webSearch ?? false,
          passesBackReasoning: reasoningPassback ?? false,
          models: models ?? const {});
    if (builtin == null && baseUrl == null) {
      throw FormatException(
          'Unknown provider "$id". Set base_url in [providers.$id] to configure a custom provider.');
    }
    if (wire != null && baseUrl == null) {
      throw FormatException(
          'providers.$id.base_url is required for a wire override');
    }
    final protocol = wire ?? builtin?.wire ?? ProviderWire.openAiCompatible;
    if (webSearch == true && protocol != ProviderWire.openAiCompatible) {
      throw FormatException(
          'providers.$id.web_search requires the openai wire; '
          'the ${protocol.name} wire has no web-search request field');
    }
    if (reasoningPassback == true && protocol != ProviderWire.openAiCompatible) {
      throw FormatException(
          'providers.$id.reasoning_passback requires the openai wire; '
          'the ${protocol.name} wire carries thinking its own way');
    }
    return ProviderDescriptor(
        id: id,
        name: name ?? builtin?.name ?? id,
        wire: protocol,
        baseUrl: baseUrl ?? builtin!.baseUrl,
        keyEnvVar: builtin?.keyEnvVar ?? '${providerEnvPrefix(id)}_API_KEY',
        fallbackKeyEnvVars: builtin?.fallbackKeyEnvVars ?? const [],
        keyStyle: protocol == ProviderWire.openAiCompatible
            ? ProviderKeyStyle.bearer
            : ProviderKeyStyle.header,
        structuredOutput: protocol == ProviderWire.openAiCompatible
            ? (structuredOutput ?? builtin?.structuredOutput)
            : null,
        supportsWebSearch: protocol == ProviderWire.openAiCompatible &&
            (webSearch ?? builtin?.supportsWebSearch ?? false),
        // The SHAPE of server-side search is the builtin API's, whatever
        // base URL routes to it (a proxy in front of DeepSeek still speaks
        // DeepSeek).
        deepSeekWebSearch: protocol == ProviderWire.openAiCompatible &&
            (builtin?.deepSeekWebSearch ?? false),
        passesBackReasoning:
            reasoningPassback ?? builtin?.reasoningPassbackOverride,
        models: {
          for (final model in {...?builtin?.models, ...?models}.values)
            model.id: ModelInfo(
                id: model.id,
                name: model.name,
                contextWindow: contextWindows[model.id] ??
                    builtin?.models[model.id]?.contextWindow ??
                    model.contextWindow,
                maxOutput:
                    builtin?.models[model.id]?.maxOutput ?? model.maxOutput,
                supportsTools: builtin?.models[model.id]?.supportsTools ??
                    model.supportsTools,
                supportsVision: builtin?.models[model.id]?.supportsVision ??
                    model.supportsVision),
        });
  }
}

String providerEnvPrefix(String id) =>
    id.toUpperCase().replaceAll(RegExp('[^A-Z0-9]'), '_');
