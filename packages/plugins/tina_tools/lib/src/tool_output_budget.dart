import 'dart:convert';

import 'package:tina_engine_2/tina_engine_2.dart';

import 'tool.dart';

/// Bounds the text recorded in model-facing tool results after every result
/// hook. Oversized content lives in a separate, session-owned log entry, so
/// compaction and resume preserve the reference without resending the text.
final class ToolOutputBudget implements Tool {
  ToolOutputBudget({this.readLimit});
  final int Function()? readLimit;
  AgentLoop? _loop;
  String? _owner;
  void Function(PluginStateEntry)? _write;
  static const defaultLimit = 24000;
  static const maxArtifactBytes = 4 * 1024 * 1024;

  void mount(AgentLoop loop, String owner) {
    _loop = loop;
    _owner = owner;
    _write = loop.stateWriter(owner);
    loop.registerToolResultLimiter(owner, limit);
  }

  int get _default => (readLimit?.call() ?? defaultLimit).clamp(1000, 64000);

  int _limitFor(ToolUse call) {
    // These tools document a bounded explicit override; all other tools
    // use the session's configured default.
    final value = call.input['max_output_chars'];
    if (const {'bash', 'exec', 'process', 'git_search', 'read_tool_output'}
            .contains(call.name) &&
        value is int &&
        value >= 1000 &&
        value <= 64000) return value;
    return _default;
  }

  ToolResult limit(ToolUse call, ToolResult result) {
    final budget = _limitFor(call);
    final bytes = utf8.encode(result.content);
    if (bytes.length <= budget) return result;
    final loop = _loop;
    final ref = 'tool-output/${loop?.seq ?? 0}';
    // The log carries the content once; its main conversation carries only
    // a small preview. A single pathological plugin cannot create an
    // unlimited artifact, either.
    final stored = bytes.length <= maxArtifactBytes
        ? result.content
        : boundedUtf8Preview(
            bytes, maxArtifactBytes, '\n… (artifact truncated at 4 MB) …\n');
    var retained = false;
    try {
      if (loop != null && _owner != null && _write != null) {
        _write!(PluginStateEntry.snapshot(
            pluginId: _owner!,
            stateKey: ref,
            schemaVersion: 1,
            value: {'text': stored, 'original_bytes': bytes.length}));
        retained = true;
      }
    } on StateError {
      // The plugin can be unloaded during a tool execution. Still bound
      // the result, without claiming a reference was saved.
    }
    final marker =
        '\n… (${bytes.length} UTF-8 bytes; ${retained ? 'use read_tool_output with ref "$ref" for more' : 'output truncated'}) …\n';
    return ToolResult(boundedUtf8Preview(bytes, budget, marker),
        images: result.images,
        loadedTools: result.loadedTools,
        isError: result.isError,
        elapsed: result.elapsed,
        timedOut: result.timedOut,
        emptyOutput: result.emptyOutput,
        timingsMs: result.timingsMs);
  }

  @override
  ToolSchema get schema => const ToolSchema(
          name: 'read_tool_output',
          description:
              'Read a retained oversized tool result by reference, including after session resume. Offset is a UTF-8 byte offset. Use the returned next_offset to continue.',
          inputSchema: {
            'type': 'object',
            'properties': {
              'ref': {'type': 'string'},
              'offset': {'type': 'integer', 'minimum': 0},
              'max_output_chars': {
                'type': 'integer',
                'minimum': 1000,
                'maximum': 64000
              },
            },
            'required': ['ref']
          });

  @override
  Future<ToolResult> execute(Map<String, dynamic> input) async {
    final ref = input['ref'];
    if (ref is! String || !RegExp(r'^tool-output/\d+$').hasMatch(ref)) {
      return ToolResult.error('ref must be a retained tool-output reference');
    }
    final text = _loop?.derive().pluginStates[_owner]?[ref]?.value?['text'];
    if (text is! String)
      return ToolResult.error(
          'No retained tool output for $ref in this session');
    final bytes = utf8.encode(text);
    final offset = input['offset'] ?? 0;
    final max = input['max_output_chars'] ?? _default;
    if (offset is! int ||
        offset < 0 ||
        offset > bytes.length ||
        max is! int ||
        max < 1000 ||
        max > 64000) {
      return ToolResult.error('Invalid offset or output size');
    }
    var start = offset;
    while (start < bytes.length && bytes[start] & 0xc0 == 0x80) {
      start++;
    }
    var end = (start + max - 96).clamp(start, bytes.length);
    while (end < bytes.length && bytes[end] & 0xc0 == 0x80) {
      end--;
    }
    final next = end < bytes.length ? '\n… (next_offset: $end)' : '';
    return ToolResult('${utf8.decode(bytes.sublist(start, end))}$next');
  }
}

String boundedUtf8Preview(List<int> bytes, int max, String marker) {
  final remaining = max - utf8.encode(marker).length;
  var head = remaining ~/ 2;
  var tail = bytes.length - (remaining - head);
  // Avoid splitting a multibyte code point.
  while (head > 0 && bytes[head] & 0xc0 == 0x80) {
    head--;
  }
  while (tail < bytes.length && bytes[tail] & 0xc0 == 0x80) {
    tail++;
  }
  return '${utf8.decode(bytes.sublist(0, head))}$marker${utf8.decode(bytes.sublist(tail))}';
}
