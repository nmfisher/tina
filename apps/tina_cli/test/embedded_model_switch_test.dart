import 'dart:convert';

import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina/session.dart';
import 'package:test/test.dart';

/// Nick's session (2026-12-17): config `zai-coding-plan/glm-5.3-flash`, then
/// a mid-session switch to deepseek-flash. The request stayed on the zai
/// route with only the model string changed — and that route, with web
/// search enabled for GLM, sent the GLM-shaped entry for a DeepSeek-backed
/// model:
///
///     HTTP 422: Failed to deserialize the JSON body into the target type:
///     tools[22].type: unknown variant 'web_search', expected 'function'
///
/// Every request here goes through the embedded leg exactly as the engine
/// makes it: the scheduling policy resolves the reference, the factory
/// builds the provider against the live configuration, the provider posts.
final class CaptureEndpoint implements HttpEndpoint {
  String? path;
  Map<String, dynamic>? body;
  @override
  Future<HttpResponse> post(String path,
      {required Map<String, String> headers, required List<int> body}) async {
    this.path = path;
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

const _tools = [
  ToolSchema(name: 'read', description: 'read a file', inputSchema: {
    'type': 'object'
  }),
];

const codingPlan = 'https://api.z.ai/api/coding/paas/v4/chat/completions';
const deepSeek = 'https://api.deepseek.com/v1/chat/completions';

/// One request for [reference] on [config]: where it went, the model the
/// server is asked for, and the `tools` entry types it carried.
Future<({String path, String model, List<String> toolTypes})> request(
    TinaConfig config, String reference) async {
  final endpoint = CaptureEndpoint();
  final factory = configuredEmbeddedProvider(config,
      environment: const {}, endpointFor: (_) => endpoint);
  final policy = configuredPolicy(config, override: factory);
  final provider = policy.targets(reference).single.create();
  addTearDown(provider.close);
  await provider
      .send(
          system: '',
          messages: const [Message(role: Role.user, content: [TextBlock('hi')])],
          tools: _tools)
      .toList();
  final tools = ((endpoint.body!['tools'] as List?) ?? const []).cast<Map>();
  return (
    path: endpoint.path!,
    model: endpoint.body!['model'] as String,
    toolTypes: [for (final tool in tools) tool['type'] as String],
  );
}

/// The reported shape: a configured coding-plan provider (search enabled for
/// GLM, as Nick had it) and the deepseek provider, side by side.
Map<String, dynamic> _document({
  bool zaiWebSearch = true,
  bool deepSeekWebSearch = false,
}) =>
    {
      'default': {'provider': 'zai-coding-plan', 'model': 'glm-5.3-flash'},
      'providers': {
        'zai-coding-plan': {
          'base_url': 'https://api.z.ai/api/coding/paas/v4',
          'api_key': 'zai-key',
          if (zaiWebSearch) 'web_search': true,
        },
        'deepseek': {
          'api_key': 'deepseek-key',
          if (deepSeekWebSearch) 'web_search': true,
        },
      },
    };

TinaConfig _config(Map<String, dynamic> document) =>
    parseTinaConfig(document).config;

void main() {
  test(
      "glm on the coding plan, then a switch to deepseek-flash moves the "
      'provider — tools[22] never reaches the zai route again', () async {
    final config = _config(_document());
    // Before the switch: GLM on the coding plan, with the search entry the
    // user enabled for it.
    final before = await request(config, 'glm-5.3-flash');
    expect(before.path, codingPlan);
    expect(before.model, 'glm-5.3-flash');
    expect(before.toolTypes, ['function', 'web_search']);
    // The switch: BOTH the provider and the model move, and the rebuilt
    // provider re-derives everything from the deepseek descriptor — no
    // search entry rides unasked on the DeepSeek route.
    final after = await request(config, 'deepseek/deepseek-flash');
    expect(after.path, deepSeek);
    expect(after.model, 'deepseek-flash');
    expect(after.toolTypes, ['function'],
        reason: "unknown variant 'web_search' must never reach a DeepSeek route");
  });

  test('the switched request takes the new provider\'s dialect', () async {
    final config =
        _config(_document(deepSeekWebSearch: true));
    final after = await request(config, 'deepseek/deepseek-flash');
    expect(after.path, deepSeek);
    expect(after.toolTypes, ['function', 'deepseek_web_search']);
  });

  test('an unqualified reference stays on the session provider', () async {
    final config = _config(_document(zaiWebSearch: false));
    final stayed = await request(config, 'deepseek-flash');
    expect(stayed.path, codingPlan);
    expect(stayed.model, 'deepseek-flash');
    expect(stayed.toolTypes, ['function']);
  });

  test('a slash-name whose first segment is not a provider stays whole',
      () async {
    final config = _config(_document(zaiWebSearch: false));
    final stayed = await request(config, 'vendor/model-x');
    expect(stayed.path, codingPlan);
    expect(stayed.model, 'vendor/model-x');
  });

  test('a coding-plan route carries no web_search entry unless it is '
      'enabled explicitly — any model', () async {
    final config = _config(_document(zaiWebSearch: false));
    for (final reference in ['glm-5.3-flash', 'glm-5.4', 'deepseek-flash']) {
      final reply = await request(config, reference);
      expect(reply.toolTypes, ['function'], reason: reference);
    }
  });
}
