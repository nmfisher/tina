/// Every wire's non-200 response goes through one place: a too-large
/// prompt becomes the typed, terminal, actionable overflow failure; a
/// 429 keeps its Retry-After and its code; auth stays terminal; other
/// 400s stay as they were.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'helpers.dart';

void main() {
  for (final wire in ['anthropic', 'openai', 'gemini']) {
    for (final suffix in ['', '\n\n', '\n\ndata: [DONE]\n\n']) {
      test('$wire HTTP 200 overflow is terminal with suffix length ${suffix.length}', () async {
        const raw = 'prompt is too long: 10001 tokens > 10000 maximum';
        final data = jsonEncode({'type':'error', 'error':{'message':raw}});
        final ep = ReplayEndpoint(HttpResponse(statusCode: 200,
            body: Stream.value(utf8.encode('data: $data$suffix'))));
        final LlmProvider provider = switch (wire) {
          'anthropic' => AnthropicProvider(model: 'm', tokenFrom: () => 'k', endpoint: ep),
          'gemini' => GeminiProvider(model: 'm', tokenFrom: () => 'k', endpoint: ep),
          _ => OpenAiCompatibleProvider(model: 'm', baseUrl: 'http://local/v1',
              tokenFrom: () => 'k', endpoint: ep)
        };
        final events = await provider.send(system: '', messages: [], tools: []).toList();
        final error = events.single as StreamError;
        expect(error.requiresUserAction, isTrue);
        expect(error.providerCode, contextOverflowCode);
        expect(error.transient, isFalse);
        expect(error.error, contains(raw));
      });
    }
  }

  StreamError errorFor(int status, Object? body, {Map<String, String> headers = const {}}) =>
      httpStreamError(
          statusCode: status,
          text: body is String ? body : jsonEncode(body),
          headers: headers);

  test('a too-large prompt is typed, terminal, actionable — raw text kept',
      () {
    final e = errorFor(400, {
      'error': {
        'message': 'Prompt 1232371 > 1048576 maximum context length',
        'type': 'invalid_request_error',
      }
    });
    expect(e.providerCode, contextOverflowCode);
    expect(e.requiresUserAction, isTrue);
    expect(e.statusCode, 400);
    expect('${e.error}', contains("The session's context is full"));
    expect('${e.error}', contains('1232371 tokens'));
    expect('${e.error}', contains('1048576'));
    expect('${e.error}', contains('Start a new session'));
    expect('${e.error}', contains('Prompt 1232371 > 1048576 maximum context length'));
  });

  test('OpenAI code form and a non-JSON body both classify', () {
    final coded = errorFor(400, {
      'error': {
        'message': "This model's maximum context length is 128000 tokens. "
            'However, you requested 130000 tokens.',
        'code': 'context_length_exceeded',
      }
    });
    expect(coded.providerCode, contextOverflowCode);
    expect('${coded.error}', contains('130000 tokens'));
    expect('${coded.error}', contains('128000'));

    final plain = errorFor(400, 'prompt is too long: 9 > 8 maximum');
    expect(plain.providerCode, contextOverflowCode);
    expect(plain.requiresUserAction, isTrue);
  });

  test('other errors are unchanged: 429 keeps Retry-After and its code, '
      'auth stays terminal, other 400s untyped', () {
    final throttled = errorFor(429, {'error': {'message': 'slow down'}},
        headers: {'retry-after': '7'});
    expect(throttled.providerCode, 'rate_limited');
    expect(throttled.retryAfter, const Duration(seconds: 7));
    expect(throttled.requiresUserAction, isFalse);
    expect('${throttled.error}', 'HTTP 429: slow down');

    final auth = errorFor(401, {'error': {'message': 'bad key'}});
    expect(auth.requiresUserAction, isTrue);
    expect(auth.providerCode, isNull);

    final other = errorFor(400, {'error': {'message': 'invalid role'}});
    expect(other.providerCode, isNull);
    expect(other.requiresUserAction, isFalse);
    expect('${other.error}', 'HTTP 400: invalid role');

    final long = errorFor(500, {
      'error': {'message': 'x' * 600}
    });
    expect('${long.error}', endsWith('…'));
  });

  test('the OpenAI-compatible wire types the 400 it receives', () async {
    final endpoint = ReplayEndpoint(HttpResponse(
        statusCode: 400,
        body: Stream.value(utf8.encode(jsonEncode({
              'error': {
                'message': 'Prompt 1232371 > 1048576 maximum context length'
              }
            })))));
    final events = await OpenAiCompatibleProvider(
            model: 'm',
            baseUrl: 'http://local/v1',
            tokenFrom: () => 'k',
            endpoint: endpoint)
        .send(system: '', messages: [], tools: [])
        .toList();
    final error = events.whereType<StreamError>().single;
    expect(error.providerCode, contextOverflowCode);
    expect(error.requiresUserAction, isTrue);
    expect('${error.error}', contains("The session's context is full"));
  });

  test('the Anthropic wire types the 400 it receives', () async {
    final endpoint = ReplayEndpoint(HttpResponse(
        statusCode: 400,
        body: Stream.value(utf8.encode(jsonEncode({
              'error': {
                'type': 'invalid_request_error',
                'message': 'prompt is too long: 215019 tokens > 200000 maximum'
              }
            })))));
    final events = await AnthropicProvider(
            model: 'm',
            tokenFrom: () => 'k',
            endpoint: endpoint)
        .send(system: '', messages: [], tools: [])
        .toList();
    final error = events.whereType<StreamError>().single;
    expect(error.providerCode, contextOverflowCode);
    expect('${error.error}', contains('215019 tokens'));
    expect('${error.error}', contains('200000'));
  });
}
