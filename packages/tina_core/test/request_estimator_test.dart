// The request-size gauge the compaction triggers and the provider policy's
// pre-send guard share: UTF-8 bytes / 4, ceil, over the FULL serialized
// request — system prompt, every message (tool-call inputs and images
// included) and the tool schemas. One function, so a trigger and a refusal
// can never disagree about whether a request fits the window.
library;

import 'package:test/test.dart';
import 'package:tina_core/tina_core.dart';

void main() {
  test('counts the system prompt, messages and tool schemas', () {
    final bare = estimateRequestTokensUtf8For(
        system: '', messages: const [], tools: const []);
    expect(bare, greaterThan(0), reason: 'the JSON envelope itself has size');

    final withSystem = estimateRequestTokensUtf8For(
        system: 'x' * 4000, messages: const [], tools: const []);
    expect(withSystem - bare, greaterThanOrEqualTo(1000),
        reason: '4000 ASCII bytes is ~1000 tokens');

    final message = Message(
        role: Role.assistant, content: const [TextBlock('hello')]);
    expect(
        estimateRequestTokensUtf8For(
            system: '', messages: [message], tools: const []),
        greaterThan(bare));

    final tool = ToolSchema(
        name: 'read',
        description: 'Read a file',
        inputSchema: const {
          'type': 'object',
          'properties': {
            'path': {'type': 'string'},
          },
        });
    expect(
        estimateRequestTokensUtf8For(
            system: '', messages: const [], tools: [tool]),
        greaterThan(bare));
  });

  test('counts tool-call inputs and images — things the transcript-text '
      'gauge deliberately does not', () {
    // A file-writing tool call: its input IS the bulk of the request.
    final write = Message(role: Role.assistant, content: [
      ToolUseBlock(id: 'c1', name: 'write', input: {'path': 'a', 'body': 'z' * 40000}),
    ]);
    final transcript = estimateTranscriptTokensChars('', [write]);
    final serialized =
        estimateRequestTokensUtf8For(system: '', messages: [write], tools: const []);
    expect(transcript, 0, reason: 'the text gauge skips tool-call inputs');
    expect(serialized, greaterThan(9000),
        reason: 'the serialized gauge counts the 40000-byte argument');

    final image = Message(role: Role.user, content: [
      ImageBlock(data: 'A' * 40000, mimeType: 'image/png'),
    ]);
    expect(
        estimateRequestTokensUtf8For(
            system: '', messages: [image], tools: const []),
        greaterThan(9000),
        reason: 'base64 image payloads reach the provider and are counted');
  });

  test('attaches the structured-output schema when present', () {
    final without = estimateRequestTokensUtf8For(
        system: '', messages: const [], tools: const []);
    final withSchema = estimateRequestTokensUtf8For(
        system: '',
        messages: const [],
        tools: const [],
        schema: {'type': 'object', 'properties': {'answer': {'type': 'string'}}});
    expect(withSchema, greaterThan(without));
  });

  test('the serialization shape is the policy guard\'s: identical inputs, '
      'identical numbers', () {
    final system = 'You are tina.';
    final messages = [
      Message(role: Role.user, content: const [TextBlock('hi')]),
    ];
    final tools = [
      ToolSchema(
          name: 'bash',
          description: 'Run',
          inputSchema: const {'type': 'object'}),
    ];
    final serialized = estimateRequestTokensUtf8For(
        system: system, messages: messages, tools: tools);
    // The same shape the policy used before this helper existed.
    final manual = estimateRequestTokensUtf8('["You are tina.",'
        '[{"role":"user","content":[{"type":"text","text":"hi"}]}],'
        '[["bash","Run",{"type":"object"}]]]');
    expect(serialized, manual);
  });
}
