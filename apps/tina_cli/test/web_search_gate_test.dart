import 'dart:convert';

import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'package:tina/session.dart';
import 'package:test/test.dart';

/// Where server-side web search rides: the composition root's gate
/// (`generationFor`) — an explicit `web_search` setting is the user's call;
/// unset, a descriptor's claim holds only on the routes it was verified on.
///
/// The regression (reported 2026-12-17 on v0.10.34, provider deepseek,
/// model deepseek-flash): `HTTP 422: Failed to deserialize the JSON body
/// into the target type: tools[22].type: unknown variant 'web_search',
/// expected 'function'` — DeepSeek's deserializer, sent the GLM-shaped
/// `web_search` entry.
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

const _tools = [
  ToolSchema(name: 'read', description: 'read a file', inputSchema: {
    'type': 'object'
  }),
];

/// The `tools` entries of the request the composition root built for
/// [config] on [model]: their `type`s.
Future<List<String>> toolTypes(TinaConfig config, String model) async {
  final endpoint = CaptureEndpoint();
  final provider =
      configuredProvider(config, model, environment: const {}, endpoint: endpoint);
  addTearDown(provider.close);
  await provider
      .send(
          system: '',
          messages: const [Message(role: Role.user, content: [TextBlock('hi')])],
          tools: _tools)
      .toList();
  final tools = (endpoint.body!['tools'] as List).cast<Map>();
  return [for (final tool in tools) tool['type'] as String];
}

/// A provider table with a credential (or the wire fails closed before it
/// posts) and whatever else the case sets.
Map<String, dynamic> _deepSeek(Map<String, dynamic> extra) => {
      'api_key': 'test-key',
      ...extra,
    };

void main() {
  group('DeepSeek', () {
    test(
        "tools[22].type: unknown variant 'web_search', expected 'function' — "
        'a route behind a proxy carries no web_search entry', () async {
      // The reported failure: the deepseek descriptor claims
      // supportsWebSearch, and on any base URL that is not the official
      // host the claim used to fire unconditionally.
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
        'providers': {
          'deepseek': _deepSeek({'base_url': 'https://deepseek.example/v1'}),
        },
      }).config;
      expect(await toolTypes(config, 'deepseek-flash'), ['function'],
          reason: 'nothing but the function tool');
    });

    test('the official endpoint: nothing without the setting, the DeepSeek '
        'entry with it — unchanged', () async {
      final off = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
        'providers': {
          'deepseek': _deepSeek(const {}),
        },
      }).config;
      expect(await toolTypes(off, 'deepseek-flash'), ['function']);
      final on = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
        'providers': {
          'deepseek': _deepSeek({'web_search': true}),
        },
      }).config;
      expect(await toolTypes(on, 'deepseek-flash'), ['function', 'deepseek_web_search']);
    });

    test('a proxy with web_search enabled explicitly gets the DeepSeek '
        'entry, never the GLM-shaped one', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'deepseek', 'model': 'deepseek-flash'},
        'providers': {
          'deepseek': _deepSeek({
            'base_url': 'https://deepseek.example/v1',
            'web_search': true,
          }),
        },
      }).config;
      expect(await toolTypes(config, 'deepseek-flash'),
          ['function', 'deepseek_web_search']);
    });
  });

  group('GLM', () {
    test('the verified chat-completions route carries the web_search entry',
        () async {
      final config = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
        'providers': {
          'glm': {'api_key': 'test-key'},
        },
      }).config;
      expect(await toolTypes(config, 'glm-5.4'), ['function', 'web_search']);
    });

    test('a coding-plan gateway carries nothing by default, the entry '
        'when enabled explicitly', () async {
      Map<String, dynamic> glm(Map<String, dynamic> extra) => {
            'glm': {
              'api_key': 'test-key',
              'base_url': 'https://api.z.ai/api/coding/paas/v4',
              ...extra,
            },
          };
      final config = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
        'providers': glm(const {}),
      }).config;
      expect(await toolTypes(config, 'glm-5.4'), ['function'],
          reason: 'the coding-plan deserializer accepts function tools only');
      final on = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
        'providers': glm({'web_search': true}),
      }).config;
      expect(await toolTypes(on, 'glm-5.4'), ['function', 'web_search']);
    });

    test('an explicit web_search = false wins on a verified route', () async {
      final config = parseTinaConfig({
        'default': {'provider': 'glm', 'model': 'glm-5.4'},
        'providers': {
          'glm': {'api_key': 'test-key', 'web_search': false},
        },
      }).config;
      expect(await toolTypes(config, 'glm-5.4'), ['function']);
    });
  });
}
