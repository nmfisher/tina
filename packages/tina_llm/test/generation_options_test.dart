import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';

/// The output-limit rules of [GenerationOptions] on the wire bodies, in
/// isolation from the composition root that resolves the limit.
void main() {
  // A prompt of ~400 bytes is ~100 tokens by the gauge (UTF-8 bytes / 4).
  final prompt = {'model': 'm', 'messages': [{'content': 'x' * 392}]};
  int gauge() => estimateRequestTokensUtf8(jsonEncode(prompt));

  test('nothing derivable: omitted on the OpenAI and Gemini wires, '
      'the fallback on the Anthropic wire', () {
    const generation = GenerationOptions();
    expect(generation.openAi({...prompt}).containsKey('max_tokens'), isFalse);
    expect(generation.gemini({...prompt, 'generationConfig': <String, dynamic>{}})!
        ['generationConfig'],
        isNot(contains('maxOutputTokens')));
    expect(generation.anthropic(prompt)['max_tokens'], 32000);
  });

  test('an explicit limit is sent as set, whatever the room', () {
    const generation = GenerationOptions(
        maxOutputTokens: 12345, contextWindow: 2000);
    expect(generation.openAi(prompt)['max_tokens'], 12345);
    expect(generation.anthropic(prompt)['max_tokens'], 12345);
    final gemini = generation.gemini({...prompt, 'generationConfig': <String, dynamic>{}})!;
    expect((gemini['generationConfig'] as Map)['maxOutputTokens'], 12345);
  });

  test('a derived limit is fitted to the room the prompt leaves, '
      'floor 1024', () {
    const generation = GenerationOptions(
        maxOutputTokens: 5000, fitOutputToContext: true, contextWindow: 2000);
    expect(generation.openAi(prompt)['max_tokens'], 2000 - gauge());
    const tight = GenerationOptions(
        maxOutputTokens: 5000, fitOutputToContext: true, contextWindow: 1010);
    expect(tight.anthropic(prompt)['max_tokens'], 1024);
    // More room than the limit: the limit itself.
    const roomy = GenerationOptions(
        maxOutputTokens: 5000, fitOutputToContext: true, contextWindow: 90000);
    expect(roomy.openAi(prompt)['max_tokens'], 5000);
    // No context window known: the fitting is off.
    const blind = GenerationOptions(
        maxOutputTokens: 5000, fitOutputToContext: true);
    expect(blind.openAi(prompt)['max_tokens'], 5000);
  });

  test("the limit's own digits never count against the prompt", () {
    const generation = GenerationOptions(
        maxOutputTokens: 5000, fitOutputToContext: true, contextWindow: 2000);
    final first = generation.openAi(prompt)['max_tokens'];
    final again = generation.openAi({...prompt, 'max_tokens': first});
    expect(again['max_tokens'], first);
  });

  test('the OpenAI field follows openAiOutputField; an older field is '
      'replaced', () {
    const generation = GenerationOptions(
        maxOutputTokens: 777, openAiOutputField: 'max_completion_tokens');
    final body = generation.openAi({...prompt, 'max_tokens': 1});
    expect(body, isNot(contains('max_tokens')));
    expect(body['max_completion_tokens'], 777);
  });
}
