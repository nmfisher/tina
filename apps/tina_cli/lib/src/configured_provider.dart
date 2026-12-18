import 'dart:collection';
import 'dart:math' as math;
import 'package:tina_providers/tina_providers.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'app_io.dart';
import 'assembly_config.dart';
import 'provider_default.dart';

/// Persist the provider with a model even when the user supplies a bare ID.
String canonicalModelReference(TinaConfig config, String model) {
  final slash = model.indexOf('/');
  if (slash > 0 &&
      descriptorByIdFor(model.substring(0, slash), config.descriptors) != null)
    return model;
  return '${config.providerId ?? 'anthropic'}/$model';
}

/// Config values override environment values; named providers keep their own
/// endpoint and credentials. The same factory builds foreground and child runs.
LlmProvider configuredProvider(
  TinaConfig config,
  String model, {
  Map<String, String>? environment,
  HttpEndpoint? endpoint,
  HttpEndpoint Function(String base) endpointFor = defaultHttpEndpoint,
  String? providerId,
}) {
  // Environment lookups go through the AppIo seam: the same map the
  // process sees natively, whatever the composition root holds.
  final env = environment ?? _AppEnvLookup();
  final id = providerId ?? config.providerId ?? 'anthropic';
  final settings = config.providers[id];
  final descriptor = descriptorByIdFor(id, config.descriptors);
  if (providerId == null &&
      config.providerId == null &&
      settings == null &&
      environment == null) {
    // The unnamed default: the Anthropic wire reading TINA_LLM_ENDPOINT /
    // TINA_LLM_TOKEN itself. The engine provider no longer builds a client
    // or reads the process environment, so the composition root supplies
    // both from tina_io — the same chain the provider used internally.
    final io = defaultAppIo();
    final base =
        io.env('TINA_LLM_ENDPOINT') ?? 'https://api.z.ai/api/anthropic';
    return AnthropicProvider(
        model: model,
        endpoint: endpoint ?? endpointFor(base),
        generation: generationFor(config, id, model),
        environment: AppIoEnvironmentPort(io));
  }
  if (descriptor == null) throw StateError('unknown configured provider');
  final prefix = providerEnvPrefix(id);
  String? nonempty(String? value) =>
      value == null || value.isEmpty ? null : value;
  final configAuth = nonempty(settings?.authToken);
  final configKey = nonempty(settings?.apiKey);
  final genericToken =
      id == 'anthropic' ? nonempty(env['TINA_LLM_TOKEN']) : null;
  final envAuth = nonempty(env['${prefix}_AUTH_TOKEN']);
  final descriptorKey = [descriptor.keyEnvVar, ...descriptor.fallbackKeyEnvVars]
      .map((key) => nonempty(env[key]))
      .whereType<String>()
      .firstOrNull;
  final token = configAuth ??
      configKey ??
      genericToken ??
      envAuth ??
      descriptorKey ??
      nonempty(env['${prefix}_API_KEY']) ??
      nonempty(env['${id.toUpperCase()}_API_KEY']) ??
      '';
  final bearer = configAuth != null ||
      (configKey == null &&
          (genericToken != null ||
              envAuth != null ||
              (descriptorKey != null &&
                  descriptor.keyStyle == ProviderKeyStyle.bearer)));
  // The stall watchdog (commit 32): [providers.<id>] stall_timeout in
  // seconds; absent (or bad) keeps the provider default (300s).
  final stallTimeout = settings?.stallTimeoutSeconds == null
      ? null
      : Duration(seconds: settings!.stallTimeoutSeconds!);
  final base = settings?.baseUrl ??
      nonempty(env['${prefix}_BASE_URL']) ??
      (id == 'anthropic' ? nonempty(env['TINA_LLM_ENDPOINT']) : null) ??
      descriptor.baseUrl;
  final generation = generationFor(config, id, model, baseUrl: base);
  return switch (descriptor.wire) {
    ProviderWire.anthropic => AnthropicProvider(
        model: model,
        generation: generation,
        endpoint: endpoint ?? endpointFor(base),
        stallTimeout: stallTimeout ?? const Duration(seconds: 300),
        deepSeekMessages: descriptor.usesDeepSeekMessages(base),
        tokenFrom: () => token,
        bearerToken: bearer),
    ProviderWire.openAiCompatible => OpenAiCompatibleProvider(
        model: model,
        generation: generation,
        baseUrl: base,
        endpoint: endpoint ?? endpointFor(base),
        stallTimeout: stallTimeout ?? const Duration(seconds: 300),
        tokenFrom: () => token,
        structuredOutput: descriptor.structuredOutput,
        passesBackReasoning: descriptor.passesBackReasoningFor(base),
        deepSeekWebSearch: descriptor.deepSeekWebSearch),
    ProviderWire.gemini => GeminiProvider(
        model: model,
        generation: generation,
        baseUrl: base,
        endpoint: endpoint ?? endpointFor(base),
        stallTimeout: stallTimeout ?? const Duration(seconds: 300),
        tokenFrom: () => token),
  };
}

/// A model reference against a configuration. A `provider/model` reference
/// whose prefix names a known provider moves BOTH the provider and the
/// model; anything else — a bare name, or a slash-name whose first segment
/// is not a provider (OpenRouter-style ids) — stays on the session's
/// provider, with the reference as the wire model (a null provider). The
/// first slash that names a provider splits.
///
/// The scheduling policy and the embedded factory resolve references the
/// same way, so they cannot disagree. They used to: the policy stripped
/// the prefix and handed the factory the bare model, and the factory built
/// the provider for the session's ORIGINAL provider — so a mid-session
/// `/model deepseek/deepseek-flash` kept the zai route and only changed the
/// model string, which is how a switched request reached a strict gateway
/// with a tool entry that route rejects (reported 2026-12-17).
(String? provider, String model) resolveModelReference(
    TinaConfig config, String reference) {
  final slash = reference.indexOf('/');
  if (slash > 0) {
    final prefix = reference.substring(0, slash);
    if (descriptorByIdFor(prefix, config.descriptors) != null) {
      return (prefix, reference.substring(slash + 1));
    }
  }
  return (null, reference);
}

/// Build providers for an embedded session using the host's HTTP transport
/// and the configuration that the assembly already resolved.
///
/// The factory takes a model REFERENCE and resolves it against the live
/// configuration on every request ([resolveModelReference]): a
/// provider-qualified reference moves the provider as well as the model,
/// and the rebuilt provider re-derives its generation options from the new
/// provider's descriptor — wire, base URL, web-search shape.
///
/// [currentConfig], when given, is read on every request: the assembly's
/// effective configuration as it is NOW, not the startup file. The factory
/// used to hold the first `TinaConfig` object, so a provider setting
/// changed later — a `max_output` from the Generation panel — reached the
/// panel and never the wire.
LlmProvider Function(String model) configuredEmbeddedProvider(
  TinaConfig config, {
  required Map<String, String> environment,
  required HttpEndpoint Function(String base) endpointFor,
  TinaConfig Function()? currentConfig,
}) {
  final live = currentConfig ?? () => config;
  String providerOf(TinaConfig c) => c.providerId ??
      (c.providers.length == 1 ? c.providers.keys.single : 'anthropic');
  // The explicit Wasm gateway override speaks the Anthropic messages API,
  // whatever the configured provider's wire; it takes the output limit
  // from the configured model the same way (fitted, or the fallback).
  final gateway = environment['TINA_LLM_ENDPOINT']?.trim();
  if (gateway != null && gateway.isNotEmpty) {
    return (reference) {
      final current = live();
      final (switched, wire) = resolveModelReference(current, reference);
      return AnthropicProvider(
        model: wire,
        endpoint: endpointFor(gateway),
        generation:
            outputGenerationFor(current, switched ?? providerOf(current), wire),
        environment: AppIoEnvironmentPort(defaultAppIo()),
      );
    };
  }

  // During discovery the host removes the selected provider's inline key
  // from the snapshot and passes it in TINA_LLM_TOKEN.
  return (reference) {
    final current = live();
    // A provider-qualified reference moves the provider too; unqualified
    // references stay on the session's provider.
    final (switched, wire) = resolveModelReference(current, reference);
    final id = switched ?? providerOf(current);
    final env = Map.of(environment);
    final token = env.remove('TINA_LLM_TOKEN');
    final owner = env['TINA_LLM_TOKEN_PROVIDER'];
    if (token != null && token.isNotEmpty && (owner == null || owner == id)) {
      env[id == 'anthropic'
              ? 'TINA_LLM_TOKEN'
              : '${providerEnvPrefix(id)}_AUTH_TOKEN'] =
          token;
    }
    return configuredProvider(
      current,
      wire,
      providerId: id,
      environment: env,
      endpointFor: endpointFor,
    );
  };
}

/// Known model restrictions shared by the UI and request construction.
/// GLM-5.3/5.4 family: https://docs.z.ai/guides/capabilities/thinking
/// (5.4 verified 2026-11: https://docs.z.ai/guides/llm/glm-5.4).
/// Both take only low/high/max, cannot turn thinking off, and default to
/// `max` on the server — so "auto" means the deepest reasoning the
/// family offers. Coding-plan aliases accept extra spellings, but those
/// do not represent additional choices (e.g. "none" still thinks at low
/// effort). Matched as a version floor so glm-5.5+ inherits until its
/// docs say otherwise.
bool _forcedThinkingGlm(String model) {
  final version = RegExp(r'^glm-(\d+)(?:\.(\d+))?')
      .firstMatch(model.split('/').last.toLowerCase());
  if (version == null) return false;
  final major = int.parse(version.group(1)!);
  final minor = int.tryParse(version.group(2) ?? '') ?? 0;
  return major > 5 || (major == 5 && minor >= 3);
}

List<String> thinkingChoicesFor(String model) {
  final name = model.split('/').last.toLowerCase();
  if (_forcedThinkingGlm(model)) {
    return const ['auto', 'low', 'high', 'max'];
  }
  if (name.startsWith('glm-5.2')) return const ['auto', 'none', 'high', 'max'];
  if (name.startsWith('glm-')) return const ['auto'];
  return const ['auto', 'none', 'low', 'medium', 'high'];
}

String? _modelEffort(String model, String? effort) {
  if (effort == null) return null;
  if (_forcedThinkingGlm(model)) {
    return switch (effort) {
      'none' || 'minimal' || 'low' => 'low',
      'medium' || 'high' => 'high',
      'xhigh' || 'max' => 'max',
      _ => effort,
    };
  }
  if (model.split('/').last.toLowerCase().startsWith('glm-5.2')) {
    return switch (effort) {
      'low' || 'medium' => 'high',
      'xhigh' => 'max',
      _ => effort,
    };
  }
  return effort;
}

GenerationOptions generationFor(TinaConfig config, String id, String model,
    {String? baseUrl}) {
  final settings = config.providers[id];
  final descriptor = descriptorByIdFor(id, config.descriptors)!;
  // A provider's thinking choice is one override, not two independently
  // inherited fields. Automatic explicitly requests the provider's defaults.
  final localEffort = settings?.reasoningEffort;
  final localBudget = settings?.thinkingBudget;
  final chosenEffort =
      localEffort ?? (localBudget != null ? null : config.reasoningEffort);
  final effort =
      _modelEffort(model, chosenEffort == 'auto' ? null : chosenEffort);
  final budget = localEffort != null
      ? null
      : localBudget ?? (chosenEffort == 'auto' ? null : config.thinkingBudget);
  // One derivation for the wire and the panel (outputLimitFor). The
  // validation below needs the number a wire that must send one sends.
  final output = outputGenerationFor(config, id, model);
  final maxOutput =
      output.maxOutputTokens ?? GenerationOptions.anthropicFallbackOutputTokens;
  if (effort != null &&
      !['none', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max']
          .contains(effort))
    throw FormatException('invalid reasoning_effort for $id');
  switch (descriptor.wire) {
    case ProviderWire.openAiCompatible:
      if (budget != null)
        throw FormatException(
            'thinking_budget is not supported by the OpenAI-compatible wire; use reasoning_effort');
    case ProviderWire.anthropic:
      if (effort == 'minimal')
        throw FormatException('Anthropic wire does not support minimal effort');
      if (budget != null &&
          budget != 0 &&
          (budget < 1024 || budget >= maxOutput))
        throw FormatException(
            'Anthropic thinking_budget must be 0 or at least 1024 and below max_tokens');
    case ProviderWire.gemini:
      if (effort != null &&
          !['none', 'minimal', 'low', 'medium', 'high'].contains(effort))
        throw FormatException(
            'Gemini thinking level must be none, minimal, low, medium or high');
      if (budget != null && effort != null)
        throw FormatException(
            'Gemini accepts either thinking_budget or reasoning_effort, not both');
  }
  return GenerationOptions(
      maxOutputTokens: output.maxOutputTokens,
      fitOutputToContext: output.fitOutputToContext,
      contextWindow: output.contextWindow,
      reasoningEffort: effort,
      thinkingBudget: descriptor.wire == ProviderWire.gemini && effort == 'none'
          ? 0
          : budget,
      // An explicit `web_search` setting is the user's call for their own
      // route — on or off. Unset, the descriptor's claim holds only on the
      // routes it was verified on (a coding-plan gateway, a proxy in front
      // of DeepSeek, do not inherit it); official DeepSeek therefore stays
      // explicit-only, as before.
      webSearch: switch (settings?.webSearch) {
        true => true,
        false => false,
        null => descriptor.supportsWebSearchOn(
            baseUrl ?? settings?.baseUrl ?? descriptor.baseUrl),
      },
      openAiOutputField: settings?.outputTokenField ??
          (id == 'openai' ? 'max_completion_tokens' : 'max_tokens'));
}

/// Construct one scheduling scope, shared by the main session and its children.
ProviderPolicyPlugin configuredPolicy(TinaConfig initialConfig,
    {LlmProvider Function(String)? override,
    TinaConfig Function()? currentConfig}) {
  // The provider and wire model a reference resolves to against the
  // live configuration: a provider-qualified reference moves both.
  (String, String) resolve(String model) {
    final config = currentConfig?.call() ?? initialConfig;
    final (switched, wire) = resolveModelReference(config, model);
    return (switched ?? config.providerId ?? 'anthropic', wire);
  }

  List<ProviderTarget> targets(String model) {
    final config = currentConfig?.call() ?? initialConfig;
    final (selected, wireModel) = resolve(model);
    if (override != null)
      return [
        ProviderTarget(
            id: 'injected',
            // The reference WHOLE: when it is provider-qualified it
            // carries the provider, and the embedded factory resolves
            // both against the live configuration
            // (resolveModelReference — the same resolver as here).
            // Stripping the prefix here kept a switched model on the
            // session's original provider.
            create: () => override(model),
            minInterval: Duration(milliseconds: config.limits.minIntervalMs),
            maxConcurrent: config.limits.maxConcurrent)
      ];
    final members = config.providers[selected]?.members ?? const <String>[];
    return [
      for (final member in members.isEmpty ? [selected] : members)
        _target(config, member, wireModel)
    ];
  }

  // Validate the selected pool's generation settings before opening resources.
  targets(initialConfig.model);
  // The window seam for the policy's pre-request overflow guard: the
  // resolved model's descriptor window, read live (a /model switch moves
  // it); null when the model is unknown to the descriptors, which leaves
  // the guard off and the provider's own 400 to say so.
  int? contextWindowOf(String model) {
    final (selected, wireModel) = resolve(model);
    final config = currentConfig?.call() ?? initialConfig;
    final window = descriptorByIdFor(selected, config.descriptors)
        ?.models[wireModel]
        ?.contextWindow;
    return window == null || window <= 0 ? null : window;
  }

  return ProviderPolicyPlugin(
      targets: targets,
      limits: initialConfig.limits,
      contextWindowOf: contextWindowOf);
}

ProviderTarget _target(TinaConfig config, String member, String fallbackModel) {
  final slash = member.indexOf('/');
  final id = slash < 0 ? member : member.substring(0, slash);
  final model = slash < 0 ? fallbackModel : member.substring(slash + 1);
  final settings = config.providers[id];
  if (settings?.disabledModels.contains(model) ?? false)
    throw FormatException('model $id/$model is disabled');
  generationFor(config, id, model);
  final rpm = settings?.requestsPerMinute;
  final interval = math.max(
      settings?.minIntervalMs ?? config.limits.minIntervalMs,
      rpm == null || rpm == 0 ? 0 : (60000 / rpm).ceil());
  return ProviderTarget(
      id: '$id/$model',
      gateKey: id,
      minInterval: Duration(milliseconds: interval),
      maxConcurrent: config.limits.maxConcurrent,
      create: () => configuredProvider(config, model, providerId: id));
}


/// The ambient environment as a read-only map over [AppIo], for call
/// sites that read the environment a configured provider authenticates
/// with.
final class _AppEnvLookup extends MapBase<String, String> {
  @override
  String? operator [](Object? key) =>
      key is String ? defaultAppIo().env(key) : null;

  @override
  Iterable<String> get keys => const <String>[];

  @override
  void operator []=(String key, String value) =>
      throw UnsupportedError('the ambient environment is read-only');

  @override
  String? remove(Object? key) =>
      throw UnsupportedError('the ambient environment is read-only');

  @override
  void clear() =>
      throw UnsupportedError('the ambient environment is read-only');
}
