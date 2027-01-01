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

  group('a rate limit is throttling, never the session ceiling', () {
    test('429 with token-per-minute prose keeps Retry-After and the code',
        () {
      for (final text in [
        'Too many tokens per minute. Please retry later.',
        'Rate exceeds the maximum limit of 100,000 tokens per minute.',
        'Rate limit reached for requests',
        'quota exceeded for this project',
      ]) {
        final e = httpStreamError(
            statusCode: 429, text: text, headers: {'retry-after': '5'});
        expect(e.providerCode, 'rate_limited', reason: text);
        expect(e.requiresUserAction, isFalse, reason: text);
        expect(e.retryAfter, const Duration(seconds: 5), reason: text);
        expect(e.statusCode, 429);
        expect('${e.error}', isNot(contains("The session's context is full")),
            reason: text);
      }
    });

    test('a 429 is throttling even when its body quotes an overflow shape',
        () {
      final e = errorFor(429,
          {'error': {'message': 'prompt is too long: 10001 tokens > 10000 maximum'}},
          headers: {'retry-after': '9'});
      expect(e.providerCode, 'rate_limited');
      expect(e.requiresUserAction, isFalse);
      expect(e.retryAfter, const Duration(seconds: 9));
    });

    test('a gateway\'s plain-text rate prose on a 500 is throttling too',
        () {
      final e = errorFor(
          500, 'Rate exceeds the maximum limit of 100,000 tokens per minute.');
      expect(e.providerCode, 'rate_limited');
      expect(e.requiresUserAction, isFalse);
      expect(e.statusCode, 500);
    });

    test('an auth failure stays terminal even with quota wording', () {
      final e = errorFor(403, {'error': {'message': 'quota exceeded: billing'}});
      expect(e.requiresUserAction, isTrue);
      expect(e.providerCode, isNull);
    });

    test('a genuine overflow is still the overflow — no rate qualifier', () {
      for (final text in [
        'This model\'s maximum context length is 128000 tokens. However, you requested 130000 tokens.',
        'prompt is too long: 215019 tokens > 200000 maximum',
        'too many tokens in the request',
      ]) {
        final e = errorFor(400, {'error': {'message': text}});
        expect(e.providerCode, contextOverflowCode, reason: text);
        expect(e.requiresUserAction, isTrue, reason: text);
      }
    });

    test('an error frame after HTTP 200 with rate prose is rate_limited', () {
      final e = frameError({
        'type': 'error',
        'error': {'type': 'rate_limit_error', 'message': 'Too many tokens per minute'}
      }, prefix: 'stream: ');
      expect(e.providerCode, 'rate_limited');
      expect(e.requiresUserAction, isFalse);
      expect('${e.error}', startsWith('stream: '));
    });

    test('through a wire: the OpenAI-compatible 429 is typed rate_limited',
        () async {
      final endpoint = ReplayEndpoint(HttpResponse(
          statusCode: 429,
          headers: {'retry-after': '3'},
          body: Stream.value(utf8.encode(jsonEncode({
                'error': {
                  'message': 'Rate exceeds the maximum limit of 100,000 tokens per minute.',
                  'type': 'tokens',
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
      expect(error.providerCode, 'rate_limited');
      expect(error.requiresUserAction, isFalse);
      expect(error.retryAfter, const Duration(seconds: 3));
    });
  });
}
