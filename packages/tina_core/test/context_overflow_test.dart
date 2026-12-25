/// A too-large prompt is recognized from the server's own words, in every
/// shape the wires see, and becomes one actionable failure: what to do,
/// the numbers, the raw text kept. An output-limit error never matches.
library;

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';

void main() {
  test('the shapes: thermion/vLLM, OpenAI code form, Anthropic, Gemini, '
      'a gateway wording — with the numbers when given', () {
    final thermion = contextOverflowIn(
        'HTTP 400: Prompt 1232371 > 1048576 maximum context length')!;
    expect(thermion.promptTokens, 1232371);
    expect(thermion.windowTokens, 1048576);

    final openai = contextOverflowIn(
        "HTTP 400: This model's maximum context length is 128000 tokens. "
        "However, you requested 130000 tokens (127000 in the messages, "
        '3000 in the completion). (code: context_length_exceeded)')!;
    expect(openai.promptTokens, 127000);
    expect(openai.windowTokens, 128000);

    final anthropic = contextOverflowIn(
        'HTTP 400: prompt is too long: 215019 tokens > 200000 maximum')!;
    expect(anthropic.promptTokens, 215019);
    expect(anthropic.windowTokens, 200000);

    final gemini = contextOverflowIn(
        'HTTP 400: {"error":{"message":"The input token count (1232371) '
        'exceeds the maximum limit of 1048576 tokens per request. Please '
        'reduce the length of the messages or tools."}}')!;
    expect(gemini.promptTokens, 1232371);
    expect(gemini.windowTokens, 1048576);

    final gateway = contextOverflowIn(
        'HTTP 400: request too large: too many input tokens for this '
        'model')!;
    expect(gateway.promptTokens, isNull);
    expect(gateway.windowTokens, isNull);

    // Thousands separators parse.
    final commas = contextOverflowIn('prompt is too long: 1,232,371 > 1,048,576')!;
    expect(commas.promptTokens, 1232371);
    expect(commas.windowTokens, 1048576);
  });

  test('not an overflow: other 400s, output limits, empty text', () {
    expect(contextOverflowIn('HTTP 400: invalid request: bad role'), isNull);
    expect(contextOverflowIn('HTTP 401: invalid api key'), isNull);
    expect(contextOverflowIn(''), isNull);
    expect(contextOverflowIn('request rate exceeds the maximum'), isNull);
    // The output-limit diagnosis names max_output and finish_reason:
    // never an overflow of the prompt.
    expect(
        contextOverflowIn('test hit max_output=8192; finish_reason=length '
            '(maximum context length not involved)'),
        isNull);
    expect(contextOverflowIn('output_limit: requested max_output=8192'),
        isNull);
  });

  test('the message says what to do, with the numbers, and keeps the raw '
      'text', () {
    final said = contextOverflowMessage(
        promptTokens: 1232371,
        windowTokens: 1048576,
        source: 'HTTP 400: Prompt 1232371 > 1048576 maximum context length');
    expect(said, contains("The session's context is full"));
    expect(said, contains('1232371 tokens'));
    expect(said, contains("context window is 1048576"));
    expect(said, contains('Start a new session'));
    expect(said, contains('tina/auto-compact'));
    expect(said, contains('continuing cannot work'));
    expect(said, endsWith(
        '[HTTP 400: Prompt 1232371 > 1048576 maximum context length]'));

    final projected = contextOverflowMessage(
        promptTokens: 1200,
        windowTokens: 1000,
        estimated: true,
        source: 'projected before sending');
    expect(projected, contains('projected at about 1200 tokens'));
    expect(projected, contains('context window is 1000'));

    final unknown = contextOverflowMessage(source: 'HTTP 400: prompt is too long');
    expect(unknown, contains('is too large'));
    expect(unknown, isNot(contains('context window is')));
  });
}
