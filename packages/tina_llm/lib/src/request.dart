/// Build the Anthropic Messages request from the transcript. DeepSeek's
/// Messages route also replays complete unsigned thinking and can activate
/// deferred tools from retained results and checkpoints.
library;

import 'dart:convert';

import 'package:tina_core/tina_core.dart';

/// One tool, wire-shaped: `{name, description, input_schema}`.
Map<String, dynamic> _toolJson(ToolSchema t, Set<String> deferred) => {
      'name': t.name,
      'description': t.description,
      'input_schema': t.inputSchema,
      if (deferred.contains(t.name)) 'defer_loading': true,
    };

/// One content block, wire-shaped. The core's JSON keys already match the
/// wire (the types were copied from it), so this is their `toJson` — with
/// reasoning handled separately because [ReasoningBlock] is transcript
/// data, not a `ContentBlock`.
Map<String, String> _toolReference(String name) =>
    {'type': 'tool_reference', 'tool_name': name};

Map<String, dynamic> _blockJson(
    ContentBlock block, Set<String> deferred, Set<String> loaded) {
  if (block is! ToolResultBlock) return block.toJson();
  final references = [
    if (!block.isError)
      for (final name in block.loadedTools)
        if (deferred.contains(name) && loaded.add(name)) _toolReference(name),
  ];
  return {
    'type': 'tool_result',
    'tool_use_id': block.toolUseId,
    'content': block.images.isEmpty && references.isEmpty
        ? block.content
        : [
            TextBlock(block.content).toJson(),
            for (final image in block.images) image.toJson(),
            ...references,
          ],
    if (block.isError) 'is_error': true,
  };
}

/// One message, wire-shaped: `{role, content}`. Reasoning blocks ride
/// ahead of the answer content as `thinking` blocks, each with its
/// signature intact.
Map<String, dynamic> _messageJson(
        Message m, Set<String> deferred, Set<String> loaded,
        {required bool deepSeekMessages}) =>
    {
      'role': m.role.name,
      'content': [
        for (final r in m.reasoning)
          if (r.complete && (deepSeekMessages || r.signature != null))
            {
              'type': 'thinking',
              'thinking': r.text,
              // Other Messages routes only receive signed thinking.
              if (r.signature != null) 'signature': r.signature,
            },
        for (final b in m.content) _blockJson(b, deferred, loaded),
      ],
    };

/// The full body for a messages call. The output limit is not this
/// function's to default: the provider writes it from the resolved
/// [GenerationOptions] (`anthropic`), always — the protocol requires it.
Map<String, dynamic> requestBody({
  required String model,
  required String system,
  required List<Message> messages,
  required List<ToolSchema> tools,
  int? maxOutputTokens,
  bool deepSeekMessages = false,
  bool deferTools = false,
}) {
  final deferred = {
    if (deferTools)
      for (final tool in tools)
        if (tool.deferLoading) tool.name,
  };
  // Conversations started on an eager route can already contain calls to
  // these tools. Keep those declarations eager through this history.
  if (deferred.isNotEmpty) {
    final activated = <String>{};
    for (final message in messages) {
      for (final block in message.content) {
        if (block is ToolUseBlock && !activated.contains(block.name)) {
          deferred.remove(block.name);
        } else if (block is ToolResultBlock && !block.isError) {
          activated.addAll(block.loadedTools);
        }
      }
      activated.addAll(message.checkpointTools);
    }
  }

  final loaded = <String>{};
  final wire = <Map<String, dynamic>>[];
  final history = deepSeekMessages ? coalesceToolResults(messages) : messages;
  for (final message in history) {
    if (!deepSeekMessages && message.isReasoningOnly) continue;
    final encoded = _messageJson(message, deferred, loaded,
        deepSeekMessages: deepSeekMessages);
    if (deepSeekMessages && (encoded['content'] as List).isEmpty) continue;
    wire.add(encoded);
    final additions = [
      for (final name in message.checkpointTools)
        if (deferred.contains(name) && loaded.add(name))
          {
            'type': 'tool_addition',
            'tool': {'type': 'tool_reference', 'name': name},
          },
    ];
    if (additions.isNotEmpty)
      wire.add({'role': 'system', 'content': additions});
  }
  return {
    'model': model,
    if (maxOutputTokens != null) 'max_tokens': maxOutputTokens,
    'stream': true,
    if (system.isNotEmpty) 'system': system,
    'messages': wire,
    if (tools.isNotEmpty)
      'tools': [for (final t in tools) _toolJson(t, deferred)],
  };
}

/// Encode the body once — the caller sends these bytes and counts them
/// for `content-length`.
List<int> encodeBody(Map<String, dynamic> body) =>
    utf8.encode(jsonEncode(body));
