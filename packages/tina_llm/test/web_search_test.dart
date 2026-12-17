// Server-side web search on the OpenAI-compatible wire: the request
// carries a `web_search` entry beside the function tools, mid-stream
// `delta.web_search` frames surface as notices (never transcript text),
// and the capability is off everywhere it was not verified. No network,
// no credentials — recorded bytes through the injected endpoint.
library;

import 'dart:async';
import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';

import 'helpers.dart';

const _queryTurn = [
  Message(role: Role.user, content: [TextBlock('what changed in dart 3.9?')]),
];

/// A plain streaming answer, plus one GLM-style web-search delta frame.
HttpResponse _answeredWithSearch() => sseResponse(200, [
      'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {
                  'web_search': [
                    {
                      'title': 'Dart 3.9 release notes',
                      'url': 'https://dart.dev/guides/language/evolution',
                    }
                  ]
                }
              }
            ]
          })}\n\n',
      'data: ${jsonEncode({
            'choices': [
              {
                'index': 0,
                'delta': {'content': 'Dart 3.9 shipped.'},
                'finish_reason': 'stop'
              }
            ]
          })}\n\n',
      'data: [DONE]\n\n',
    ]);

Stream<StreamEvent> _send(LlmProvider provider) =>
    provider.send(system: '', messages: _queryTurn, tools: const []);

void main() {
  group('generation options', () {
    test('official DeepSeek uses native search only on Flash in thinking mode',
        () async {
      for (final (model, effort, expected) in [
        ('deepseek-flash', 'low', true),
        ('deepseek-flash', 'none', false),
        ('deepseek-v4-pro', 'low', false),
      ]) {
        final endpoint = ReplayEndpoint(_answeredWithSearch());
        final provider = OpenAiCompatibleProvider(
          model: model,
          baseUrl: 'https://api.deepseek.com/v1',
          tokenFrom: () => 'test',
          endpoint: endpoint,
          generation: GenerationOptions(webSearch: true, reasoningEffort: effort),
        );
        addTearDown(provider.close);
        await _send(provider).drain<void>();
        expect(endpoint.body!['tools'],
            expected ? [{'type': 'deepseek_web_search'}] : null);
        expect(provider.canReuseCompactionPrefix, !expected);
      }
    });

    test('a DeepSeek route behind a proxy gets the DeepSeek entry, never '
        'the GLM one', () async {
      // Reported 2026-12 on v0.10.34: `HTTP 422: Failed to deserialize the
      // JSON body into the target type: tools[22].type: unknown variant
      // 'web_search', expected 'function'` — DeepSeek's own deserializer,
      // sent the GLM-shaped entry because the route's base URL was not the
      // official host. The shape follows the API the route speaks.
      final endpoint = ReplayEndpoint(_answeredWithSearch());
      final provider = OpenAiCompatibleProvider(
        model: 'deepseek-flash',
        baseUrl: 'https://deepseek-proxy.example/v1',
        tokenFrom: () => 'test',
        endpoint: endpoint,
        deepSeekWebSearch: true,
        generation: const GenerationOptions(webSearch: true, reasoningEffort: 'low'),
      );
      addTearDown(provider.close);
      await _send(provider).drain<void>();
      expect(endpoint.body!['tools'], [{'type': 'deepseek_web_search'}]);
    });

    test('a route nobody vouched for keeps the generic entry', () async {
      final endpoint = ReplayEndpoint(_answeredWithSearch());
      final provider = OpenAiCompatibleProvider(
        model: 'deepseek-flash',
        baseUrl: 'https://relay.example/v1',
        tokenFrom: () => 'test',
        endpoint: endpoint,
        generation: const GenerationOptions(webSearch: true, reasoningEffort: 'low'),
      );
      addTearDown(provider.close);
      await _send(provider).drain<void>();
      expect(endpoint.body!['tools'], [
        {'type': 'web_search', 'web_search': {'enable': true}},
      ]);
    });

    test('web search appends a non-function entry beside function tools', () {
      final body = GenerationOptions(webSearch: true).openAi(
        chatCompletionsBody(
          model: 'glm-5.3',
          system: 'be brief',
          messages: _queryTurn,
          tools: const [
            ToolSchema(name: 'read', description: 'read a file',
                inputSchema: {'type': 'object'}),
          ],
        ),
      );
      final tools = body['tools'] as List;
      expect(tools, hasLength(2));
      final byType = {
        for (final t in tools.cast<Map>()) t['type'] as String: t,
      };
      expect(byType.keys, unorderedEquals(['function', 'web_search']));
      expect(byType['web_search'], {
        'type': 'web_search',
        'web_search': {'enable': true},
      });
      expect(byType['function']!['function'], containsPair('name', 'read'));
    });

    test('web search creates the tools list when no function tools exist', () {
      final body = GenerationOptions(webSearch: true).openAi(
        chatCompletionsBody(
            model: 'glm-5.3',
            system: '',
            messages: _queryTurn,
            tools: const []),
      );
      expect(body['tools'], [
        {
          'type': 'web_search',
          'web_search': {'enable': true},
        }
      ]);
    });

    test('web search off leaves the request untouched', () {
      final body = GenerationOptions().openAi(chatCompletionsBody(
          model: 'm', system: '', messages: _queryTurn, tools: const []));
      expect(body.containsKey('tools'), isFalse);
    });

    test('the other wires ignore the option', () {
      const body = <String, dynamic>{};
      expect(GenerationOptions(webSearch: true).anthropic(Map.of(body)),
          isNot(contains('tools')));
      expect(GenerationOptions(webSearch: true).gemini(Map.of(body)),
          isNot(contains('tools')));
    });
  });

  group('on the wire', () {
    test('glm streams search deltas as notices and still completes', () async {
      final endpoint = ReplayEndpoint(_answeredWithSearch());
      final provider = OpenAiCompatibleProvider(
        model: 'glm-5.3',
        baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
        tokenFrom: () => 'test',
        endpoint: endpoint,
        generation: const GenerationOptions(webSearch: true),
      );
      addTearDown(provider.close);
      final events = await _send(provider).toList();
      expect(events.whereType<StreamError>(), isEmpty);
      final notices = events.whereType<StreamNotice>().toList();
      expect(notices, hasLength(1));
      expect(notices.single.text, contains('web search: 1 result'));
      final completion = events.whereType<MessageComplete>().single;
      expect(
        completion.content.whereType<TextBlock>().single.text,
        'Dart 3.9 shipped.',
      );
      // The search frame named no tool call, so none was fabricated.
      expect(completion.content.whereType<ToolUseBlock>(), isEmpty);
    });

    test('search deltas without the option still notice, never crash',
        () async {
      final endpoint = ReplayEndpoint(_answeredWithSearch());
      final provider = OpenAiCompatibleProvider(
        model: 'glm-5.3',
        baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
        tokenFrom: () => 'test',
        endpoint: endpoint,
      );
      addTearDown(provider.close);
      final events = await _send(provider).toList();
      expect(events.whereType<StreamError>(), isEmpty);
      expect(events.whereType<StreamNotice>(), hasLength(1));
    });

    test('the descriptor capability is verified-on only where checked', () {
      expect(descriptorById('glm')!.supportsWebSearch, isTrue);
      expect(descriptorById('deepseek')!.supportsWebSearch, isTrue);
      for (final id in ['anthropic', 'openai', 'gemini', 'openrouter']) {
        expect(descriptorById(id)!.supportsWebSearch, isFalse,
            reason: '$id was not verified for web search');
      }
    });

    test('the GLM-shaped entry is verified on the chat-completions routes '
        'only', () {
      for (final verified in [
        'https://open.bigmodel.cn/api/paas/v4',
        'https://open.bigmodel.cn/api/paas/v4/',
        'https://api.z.ai/api/paas/v4/chat/completions',
      ]) {
        expect(webSearchVerifiedOn(verified), isTrue, reason: verified);
      }
      for (final unverified in [
        // The coding-plan gateways accept `function` tools only.
        'https://api.z.ai/api/coding/paas/v4',
        'https://open.bigmodel.cn/api/coding/paas/v4',
        'https://api.deepseek.com/v1',
        'https://api.openai.com/v1',
        'http://open.bigmodel.cn/api/paas/v4',
        'not a url',
      ]) {
        expect(webSearchVerifiedOn(unverified), isFalse, reason: unverified);
      }
      final glm = descriptorById('glm')!;
      expect(glm.supportsWebSearchOn(glm.baseUrl), isTrue);
      expect(glm.supportsWebSearchOn('https://api.z.ai/api/coding/paas/v4'),
          isFalse);
      expect(
          descriptorById('deepseek')!
              .supportsWebSearchOn('https://api.deepseek.com/v1'),
          isFalse,
          reason: 'DeepSeek never takes the GLM-shaped entry: explicit only');
    });

    test('a plain answer produces no notice and no diagnostics drift',
        () async {
      final endpoint = ReplayEndpoint(sseResponse(200, [
        'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'hi'},
                  'finish_reason': 'stop'
                }
              ]
            })}\n\n',
        'data: [DONE]\n\n',
      ]));
      final provider = OpenAiCompatibleProvider(
        model: 'm',
        baseUrl: 'https://api.openai.com/v1',
        tokenFrom: () => 'test',
        endpoint: endpoint,
      );
      addTearDown(provider.close);
      final events = await _send(provider).toList();
      expect(events.whereType<StreamNotice>(), isEmpty);
      expect(events.whereType<StreamError>(), isEmpty);
    });
  });
}
