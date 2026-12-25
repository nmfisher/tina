import 'package:tina_core/tina_core.dart';

import 'read_tool.dart';
import 'tool.dart';

/// One request for independent file ranges. Paths that might require approval
/// are read serially so approval dialogs cannot overlap.
final class ReadManyTool implements Tool {
  ReadManyTool(this.reader, {this.canReadConcurrently, this.concurrentExecute});

  final ReadTool reader;
  final bool Function(String path)? canReadConcurrently;
  final Future<ToolResult> Function(Map<String, dynamic>)? concurrentExecute;

  @override
  ToolSchema get schema => const ToolSchema(
          name: 'read_many',
          description: 'Read several independent file ranges in one call. Each '
              'range uses the same filePath, offset, column and limit as read. Returns '
              'numbered lines with a bounded per-file and aggregate output.',
          inputSchema: {
            'type': 'object',
            'properties': {
              'files': {
                'type': 'array',
                'minItems': 1,
                'maxItems': 8,
                'items': {
                  'type': 'object',
                  'properties': {
                    'filePath': {'type': 'string'},
                    'offset': {'type': 'integer', 'minimum': 1},
                    'column': {'type': 'integer', 'minimum': 1},
                    'limit': {'type': 'integer', 'minimum': 1},
                  },
                  'required': ['filePath'],
                },
              },
            },
            'required': ['files'],
          });

  @override
  Future<ToolResult> execute(Map<String, dynamic> input) async {
    final raw = input['files'];
    if (raw is! List ||
        raw.isEmpty ||
        raw.length > 8 ||
        raw.any((item) =>
            item is! Map ||
            item['filePath'] is! String ||
            (item['filePath'] as String).isEmpty ||
            (item['offset'] != null &&
                (item['offset'] is! int || item['offset'] < 1)) ||
            (item['column'] != null &&
                (item['column'] is! int || item['column'] < 1)) ||
            (item['limit'] != null &&
                (item['limit'] is! int || item['limit'] < 1)))) {
      return ToolResult.error('files must contain 1–8 valid file ranges');
    }
    final files =
        raw.map((item) => Map<String, dynamic>.from(item as Map)).toList();
    final results = <ToolResult>[];
    // A small result budget per file prevents one huge file from hiding the
    // remaining results. The ordinary reader returns the next line number.
    final budget = 24000 ~/ files.length;
    for (final file in files) {
      file['max_chars'] = budget - 256;
    }
    if (files.every((file) =>
        canReadConcurrently?.call(file['filePath'] as String) == true)) {
      results.addAll(
          await Future.wait(files.map(concurrentExecute ?? reader.execute)));
    } else {
      for (final file in files) {
        results.add(await reader.execute(file));
      }
    }
    final buffer = StringBuffer();
    for (var index = 0; index < files.length; index++) {
      buffer.writeln('--- ${files[index]['filePath']} ---');
      buffer.writeln(results[index].content);
    }
    return ToolResult(buffer.toString(),
        isError: results.every((result) => result.isError));
  }
}
