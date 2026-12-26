import 'dart:convert';

import 'package:tina_core/tina_core.dart';
import 'binary_kind.dart';
import 'default_file_system.dart';
import 'tool_descriptions.dart';

import 'tool.dart';
import 'tool_file_system.dart';

class ReadTool implements Tool {
  /// The workspace root relative paths resolve against. Null retains
  /// standalone cwd-relative behavior.
  final String? workspaceRoot;

  /// The filesystem this tool reads through. Defaults to the real filesystem,
  /// so tests that inject [MemoryFileSystem] are the only ones that need to.
  final FileSystem fs;

  /// Resolves and routes every path: workspace resolution and the sandbox
  /// boundary live here, not in the tool body.
  final ToolFileSystem _routes;

  ReadTool({FileSystem? fs, this.workspaceRoot})
      : fs = fs ?? defaultFileSystem(),
        _routes = ToolFileSystem.of(fs ?? defaultFileSystem(),
            workspaceRoot: workspaceRoot);

  static const int defaultLimit = 2000;
  static const int byteCap = 24000;

  @override
  ToolSchema get schema => const ToolSchema(
        describe: describeRead,
        name: 'read',
        description:
            'Read a text file. Returns lines numbered "N: <line>". Default '
            'limit is 2000 lines and 24000 characters. Use offset/limit (1-indexed) for '
            'larger files and resume long lines with the returned column. '
            'This tool returns text only. It identifies binary images and '
            'returns SVG markup as text.',
        inputSchema: {
          'type': 'object',
          'properties': {
            'filePath': {
              'type': 'string',
              'description': 'Absolute or cwd-relative path.',
            },
            'offset': {
              'type': 'integer',
              'description': '1-indexed first line to include.',
            },
            'column': {
              'type': 'integer',
              'minimum': 1,
              'description': '1-indexed UTF-16 column on the first line.',
            },
            'max_chars': {
              'type': 'integer',
              'minimum': 1000,
              'maximum': byteCap
            },
            'limit': {
              'type': 'integer',
              'description': 'Maximum number of lines to include.',
            },
          },
          'required': ['filePath'],
        },
      );

  @override
  Future<ToolResult> execute(Map<String, dynamic> input) async {
    final rawPath = input['filePath'];
    if (rawPath is! String || rawPath.isEmpty) {
      return ToolResult.error('filePath is required');
    }
    final offset = input['offset'] ?? 1;
    final column = input['column'] ?? 1;
    if (column is! int || column < 1) {
      return ToolResult.error('column must be a positive integer');
    }
    final limit = input['limit'] ?? defaultLimit;
    final maxChars = input['max_chars'] ?? byteCap;
    if (offset is! int || offset < 1 || limit is! int || limit < 1) {
      return ToolResult.error('offset and limit must be positive integers');
    }
    if (maxChars is! int || maxChars < 1000 || maxChars > byteCap) {
      return ToolResult.error('max_chars must be between 1000 and $byteCap');
    }
    // The boundary precedes any existence probe: resolve and route the
    // operation through the wrapper BEFORE probing. run() makes the decision
    // (structural checks + table/approver) once at entry; the seam read
    // below re-guards internally and recognizes that decision instead of
    // asking again.
    final path = _routes.resolve(rawPath);
    return _routes.run(
        FileOp.read, path, () => _read(path, offset, column, limit, maxChars));
  }

  Future<ToolResult> _read(
      String path, int offset, int column, int limit, int maxChars) async {
    if (!await fs.fileExists(path)) {
      return ToolResult.error('File not found: $path');
    }
    final bytes = await fs.readFileBytes(path);
    // What the file is, by its first bytes, before any decoding: an
    // image is named and refused by this text-only tool. Any
    // other identified binary is named with a hint; an unrecognized
    // binary says so. The model reads why and stops guessing.
    final kind = binaryKind(bytes);
    if (kind != null && kind.isImage) {
      return ToolResult.error(imageRefusal(path, kind, bytes.length));
    }
    if (kind != null || _looksBinary(bytes)) {
      return ToolResult.error(binaryRefusal(path, kind, bytes.length));
    }
    final text = utf8.decode(bytes, allowMalformed: true);
    final lines = const LineSplitter().convert(text);

    final startIdx = offset - 1;
    final endIdx = (startIdx + limit).clamp(0, lines.length);
    if (startIdx >= lines.length) {
      return ToolResult('(empty: offset $offset is past EOF; file has '
          '${lines.length} lines)');
    }

    final first = lines[startIdx];
    bool splitsPair(String line, int at) => at > 0 && at < line.length &&
        (line.codeUnitAt(at) & 0xfc00) == 0xdc00;
    if (column - 1 > first.length || splitsPair(first, column - 1)) {
      return ToolResult.error('Invalid column $column on line $offset');
    }
    final width = endIdx.toString().length;
    final out = StringBuffer();
    if (offset == 1 && column == 1 && looksLikeSvg(bytes)) {
      final size = svgSize(text);
      final attrs = [
        if (size.width != null) 'width="${size.width}"',
        if (size.height != null) 'height="${size.height}"',
        if (size.width == null && size.viewBox != null)
          'viewBox="${size.viewBox}"',
      ].where((attr) => attr.length <= 96).toList();
      final shown = attrs.isEmpty ? '' : ', ${attrs.join(', ')}';
      out.writeln('SVG image (text markup$shown): the read tool returns markup.');
    }
    for (var i = startIdx; i < endIdx; i++) {
      final line = lines[i];
      final prefix = '${(i + 1).toString().padLeft(width)}: ';
      final start = i == startIdx ? column - 1 : 0;
      final available = maxChars - out.length - prefix.length - 1;
      // Leave room for a continuation if another line follows.
      if (line.length - start > available - (i + 1 < lines.length ? 80 : 0)) {
        if (i != startIdx) {
          out.writeln('… (output limit reached; use offset ${i + 1})');
        } else {
          // Only split an oversized first line. The optional SVG header
          // consumes space but never counts as a line of file content.
          var end = start + available - 80;
          if (splitsPair(line, end)) end--;
          out.writeln('$prefix${line.substring(start, end)}');
          out.writeln('… (line truncated; use offset $offset, column ${end + 1})');
        }
        return ToolResult(out.toString());
      }
      out.writeln('$prefix${line.substring(start)}');
    }
    if (endIdx < lines.length) {
      out.writeln('… (${lines.length - endIdx} more lines; use offset ${endIdx + 1})');
    }
    return ToolResult(out.toString());
  }

  bool _looksBinary(List<int> bytes) {
    final n = bytes.length < 512 ? bytes.length : 512;
    for (var i = 0; i < n; i++) {
      if (bytes[i] == 0) return true;
    }
    return false;
  }
}
