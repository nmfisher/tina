/// Mistral's reasoning models change the SHAPE of `delta.content`
/// mid-response (docs: Reasoning → Streaming):
///
/// 1. thinking phase — `delta.content` is a list holding a ThinkChunk:
///    `{"type":"thinking","thinking":[{"type":"text","text":"…"}]}`
/// 2. transition — ONE list holding the closing ThinkChunk AND the first
///    TextChunk: `[{"type":"thinking",…},{"type":"text","text":"…"}]`
/// 3. answer phase — `delta.content` is a plain string again.
///
/// A parser that reads only string content drops the whole thinking
/// phase and, with it, the first piece of every answer — the chopped
/// response starts Nick saw on mistral-5-flash ("Output modalities:
/// Text, Reasoning"), and the chopped `{"` that made every classifier
/// decision invalid JSON. These fixtures are the documented shapes.
library;

import 'dart:convert';

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';
import 'package:tina_llm/tina_llm.dart';
import 'helpers.dart';

String data(Object? body) => 'data: ${body is String ? body : jsonEncode(body)}\n\n';

Map<String, Object?> chunk(Object? content,
        {String? finish, bool role = false, Map<String, Object?>? usage}) =>
    {
      'id': '0d93cd053f4c4b3ca627ccd07cf2f18c',
      'object': 'chat.completion.chunk',
      'created': 1773842038,
      'model': 'mistral-5-flash',
      'choices': [
        {
          'index': 0,
          'delta': {
            if (role) 'role': 'assistant',
            'content': content,
          },
          'finish_reason': finish,
        }
      ],
      if (usage != null) 'usage': usage,
    };

/// A ThinkChunk as the wire sends it inside `delta.content`.
Map<String, Object?> think(String text) => {
      'type': 'thinking',
      'thinking': [
        {'type': 'text', 'text': text}
      ],
    };

/// A TextChunk as the wire sends it inside `delta.content`.
Map<String, Object?> text(String text) => {'type': 'text', 'text': text};

const usage = {
  'prompt_tokens': 25,
  'completion_tokens': 187,
  'total_tokens': 212,
};

Future<List<StreamEvent>> replay(List<String> frames) =>
    OpenAiCompatibleProvider(
      model: 'mistral-5-flash',
      baseUrl: 'https://api.mistral.ai/v1',
      tokenFrom: () => 'fake',
      endpoint: ReplayEndpoint(sseResponse(200, frames)),
    ).send(system: '', messages: [], tools: []).toList();

String answerText(List<StreamEvent> events) => events
    .whereType<MessageComplete>()
    .single
    .content
    .whereType<TextBlock>()
    .map((b) => b.text)
    .join();

void main() {
  test('a reasoning response: thinking, the transition, the answer — '
      'assembled whole, thinking surfaced as reasoning', () async {
    final frames = [
      data(chunk('', role: true)),
      data(chunk([think('Let me think. ')])),
      data(chunk([think('17 * 20 is 340 and 17 * 3 is 51. ')])),
      // The transition: the closing ThinkChunk and the FIRST answer
      // piece ride in one list.
      data(chunk([think('So 391.')],)),
      data(chunk([
        {'type': 'thinking', 'thinking': <Object?>[]},
        text('17 * 23 = '),
      ])),
      data(chunk('391.')),
      // A fence-wrapped block arrives in pieces and must survive whole.
      data(chunk('\n\n```json\n{"answer": ')),
      data(chunk('391}\n```', finish: 'stop', usage: usage)),
      data('[DONE]'),
    ];

    final events = await replay(frames);

    expect(events.whereType<StreamError>(), isEmpty);
    // Every streamed text delta, the transition's included.
    expect(events.whereType<TextDelta>().map((d) => d.text).join(),
        '17 * 23 = 391.\n\n```json\n{"answer": 391}\n```');
    // The thinking phase is reasoning, one block, in order.
    final reasoning = events.whereType<ReasoningDelta>().toList();
    expect(reasoning.map((d) => d.text).join(),
        'Let me think. 17 * 20 is 340 and 17 * 3 is 51. So 391.');
    expect(reasoning.first.startsBlock, isTrue);
    expect(reasoning.skip(1).every((d) => !d.startsBlock), isTrue);
    // The completion carries the same whole text.
    final completion = events.whereType<MessageComplete>().single;
    expect(answerText(events), '17 * 23 = 391.\n\n```json\n{"answer": 391}\n```');
    expect(completion.stopReason, 'stop');
    expect(completion.usage!.inputTokens, 25);
    expect(completion.usage!.outputTokens, 187);
    expect(completion.diagnostics!.reasoningObserved, isTrue);
  });

  test('a classifier decision through the same shape is whole JSON',
      () async {
    const decision =
        '{"decision":"ALLOW","reason":"Read-only.","accesses":[],"coverage":"complete","unresolved":[]}';
    final frames = [
      data(chunk('', role: true)),
      data(chunk([think('The command only reads. ')])),
      // The first piece of the JSON is the transition's TextChunk — the
      // `{"` whose loss made every decision invalid.
      data(chunk([
        think('ALLOW.'),
        text('{"decision":'),
      ])),
      for (final piece in [
        '"ALLOW","reason":"Read-only.",',
        '"accesses":[],"coverage":"complete",',
        '"unresolved":[]}',
      ])
        data(chunk(piece, finish: piece.endsWith('}') ? 'stop' : null)),
      data('[DONE]'),
    ];

    final assembled = answerText(await replay(frames));

    expect(assembled, decision);
    expect(jsonDecode(assembled), isA<Map<String, dynamic>>());
  });

  test('a non-reasoning response is unchanged, text in the first delta '
      'included', () async {
    final frames = [
      data(chunk('Hello', role: true)),
      data(chunk(' world', finish: 'stop', usage: usage)),
      data('[DONE]'),
    ];

    final events = await replay(frames);

    expect(answerText(events), 'Hello world');
    expect(events.whereType<ReasoningDelta>(), isEmpty);
  });

  test('list shapes this code does not know are ignored, never fatal',
      () async {
    final frames = [
      data(chunk('', role: true)),
      data(chunk([
        {'type': 'citation', 'url': 'https://example'},
        {'type': 'thinking', 'thinking': <Object?>[]},
        {'type': 'text', 'text': ''},
        {'type': 'image'},
      ])),
      data(chunk([text('ok')], finish: 'stop')),
      data('[DONE]'),
    ];

    final events = await replay(frames);

    expect(events.whereType<StreamError>(), isEmpty);
    expect(answerText(events), 'ok');
    expect(events.whereType<ReasoningDelta>(), isEmpty);
  });
}
