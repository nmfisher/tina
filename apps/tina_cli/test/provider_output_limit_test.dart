import 'dart:convert';

import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina/session.dart';
import 'package:test/test.dart';

/// The request's output limit: one derivation for the wire and the
/// Generation panel (opencode semantics). The numbers are the reported
/// case's: a discovered OpenAI-compatible provider whose models.dev record
/// gives its model a 1 048 560 output limit in a 1 048 576 context, shown
/// as "Automatic (1,048,560)" — while the wire carried max_tokens=8192.
final class CaptureEndpoint implements HttpEndpoint {
  Map<String, dynamic>? body;
  @override
  Future<HttpResponse> post(String path,
      {required Map<String, String> headers, required List<int> body}) async {
    this.body = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return const HttpResponse(statusCode: 200);
  }

  @override
  Future<HttpResponse> get(String path,
          {Map<String, String> headers = const {}}) =>
      throw UnimplementedError();

  @override
  void close() {}
}

const wireModel = 'DeepSeek-V4.1-Flash';

ProviderDescriptor deepseek(
        {ProviderWire wire = ProviderWire.openAiCompatible,
        int? output = 1048560,
        int context = 1048576}) =>
    ProviderDescriptor(
        id: 'deepseek-ai',
        name: 'DeepSeek',
        wire: wire,
        baseUrl: 'https://api.deepseek.example/v1',
        keyEnvVar: 'DEEPSEEK_AI_API_KEY',
        keyStyle: ProviderKeyStyle.bearer,
        models: {
          wireModel: ModelInfo(
              id: wireModel,
              name: 'DeepSeek V4.1 Flash',
              contextWindow: context,
              maxOutput: output),
        });

/// The OpenAI-compatible wire's output field for a non-`openai` provider.
const limitField = 'max_tokens';

/// What the embedded leg sent for [reference], through one shared
/// capture endpoint (the embedded factory of the wasm composition).
Future<Map<String, dynamic>> sent(TinaConfig config,
    {String reference = wireModel, TinaConfig Function()? currentConfig}) async {
  final endpoint = CaptureEndpoint();
  // A token, or the wire fails closed before it posts anything.
  final factory = configuredEmbeddedProvider(config,
      environment: const {'DEEPSEEK_AI_API_KEY': 'test-token'},
      endpointFor: (_) => endpoint,
      currentConfig: currentConfig);
  // The real path: the scheduling policy resolves the model reference
  // and hands the factory its provider.
  final policy =
      configuredPolicy(config, override: factory, currentConfig: currentConfig);
  final provider = policy.targets(reference).single.create();
  addTearDown(provider.close);
  // One user message: the OpenAI-compatible wire refuses an empty
  // transcript before it posts anything.
  await provider
      .send(
          system: '',
          messages: const [Message(role: Role.user, content: [TextBlock('hello')])],
          tools: [])
      .toList();
  return endpoint.body!;
}

/// The input estimate the fitting uses, recomputed from what was sent
/// without the output field: the serialized request's UTF-8 bytes / 4.
int inputEstimate(Map<String, dynamic> body) => estimateRequestTokensUtf8(
    jsonEncode({...body}..remove(limitField)..remove('generationConfig')));

void main() {
  group('the embedded leg resolves the model reference', () {
    test('a provider/model reference reaches the wire as the wire model, '
        'with the catalogue limit', () async {
      // The picker hands the host `provider/model`; the panel reads the
      // bare `model`. The same lookup must serve both.
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
      }, descriptors: [deepseek()]).config;
      final body = await sent(config, reference: 'deepseek-ai/$wireModel');
      expect(body['model'], wireModel);
      // 1 048 560 capped at 256 000; the 1 048 576 context leaves room.
      expect(body[limitField], 256000);
      expect(generationFor(config, 'deepseek-ai', wireModel).maxOutputTokens,
          body[limitField],
          reason: 'the panel and the wire resolve the same number');
    });
  });

  group('the derived limit is fitted to the room the prompt leaves', () {
    test('an explicit model context window overrides catalogue metadata',
        () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
        'providers': {
          'deepseek-ai': {
            'context_windows': {wireModel: 20000},
          },
        },
      }, descriptors: [deepseek(output: 32000)]).config;
      final body = await sent(config);
      expect(body[limitField], 20000 - inputEstimate(body));
    });

    test('configured context windows must be positive integers', () {
      for (final invalid in [0, -1, 1.5, '20000']) {
        expect(
            () => parseTinaConfig({
                  'providers': {
                    'deepseek-ai': {
                      'context_windows': {wireModel: invalid},
                    },
                  },
                }, descriptors: [deepseek()]),
            throwsFormatException);
      }
    });

    test('min(limit, context - input), the cap first', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
      }, descriptors: [deepseek(output: 32000, context: 20000)]).config;
      final body = await sent(config);
      expect(body[limitField], 20000 - inputEstimate(body));
    });

    test('never below 1024', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
      }, descriptors: [deepseek(output: 32000, context: 1000)]).config;
      final body = await sent(config);
      expect(body[limitField], 1024);
    });
  });

  group('nothing derivable', () {
    test('the OpenAI-compatible wire omits max_tokens', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
      }, descriptors: [deepseek(output: null)]).config;
      final body = await sent(config);
      expect(body, isNot(contains(limitField)));
    });

    test('the Anthropic wire sends 32 000', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek-ai', 'model': wireModel},
      }, descriptors: [deepseek(wire: ProviderWire.anthropic, output: null)])
          .config;
      final body = await sent(config);
      expect(body['max_tokens'], 32000);
    });
  });

  test('an explicit max_output wins and is sent as set', () async {
    final config = parseTinaConfig({
      'default': {'provider': 'deepseek-ai', 'model': wireModel},
      'providers': {
        'deepseek-ai': {'max_output': 1234},
      },
    }, descriptors: [deepseek(output: 32000, context: 1100)]).config;
    final body = await sent(config);
    expect(body[limitField], 1234);
  });

  test('the embedded leg derives from the live configuration', () async {
    final startup = parseTinaConfig({
      'default': {'provider': 'deepseek-ai', 'model': wireModel},
    }, descriptors: [deepseek()]).config;
    final live = parseTinaConfig({
      'default': {'provider': 'deepseek-ai', 'model': wireModel},
      'providers': {
        'deepseek-ai': {'max_output': 5000},
      },
    }, descriptors: [deepseek()]).config;
    final body = await sent(startup, currentConfig: () => live);
    expect(body[limitField], 5000);
  });
}
