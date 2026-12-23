import 'package:path/path.dart' as p;

/// Thrown by the shared input helpers when a tool's input map is missing a
/// required field or holds a wrong-typed value. Tools catch this and surface
/// it verbatim via `ToolResult.error`; callers should not need to handle it.
class ToolValidationException implements Exception {
  final String message;
  const ToolValidationException(this.message);

  @override
  String toString() => message;
}

/// Reads a required, non-empty string field. Throws [ToolValidationException]
/// with `'$key is required'` if absent, null, empty, or not a string — matching
/// the phrasing every tool already used by hand.
String requiredString(Map<String, dynamic> input, String key) {
  final value = input[key];
  if (value is String && value.isNotEmpty) return value;
  throw ToolValidationException('$key is required');
}

/// Reads an optional string field, or `null` if absent/not a string.
String? optionalString(Map<String, dynamic> input, String key) {
  final value = input[key];
  return value is String ? value : null;
}

/// Reads an optional int field, or `null` if absent/not an int.
int? optionalInt(Map<String, dynamic> input, String key) {
  final value = input[key];
  return value is int ? value : null;
}

/// Reads an optional bool field, or `null` if absent/not a bool.
bool? optionalBool(Map<String, dynamic> input, String key) {
  final value = input[key];
  return value is bool ? value : null;
}

/// Resolve a model-supplied path against the workspace root, when scoped.
String resolveToolPath(String path, String? workspaceRoot) =>
    workspaceRoot == null || p.isAbsolute(path)
        ? path
        : p.normalize(p.join(workspaceRoot, path));

/// A per-call directory is resolved from the session directory, without
/// changing the directory of the host or subsequent tool calls.
String? processWorkingDirectory(
    Map<String, dynamic> input, String? sessionDirectory) {
  if (input.containsKey('working_directory') &&
      input.containsKey('workdir') &&
      input['working_directory'] != input['workdir']) {
    throw const ToolValidationException(
        'working_directory and workdir disagree');
  }
  if (!input.containsKey('working_directory') &&
      !input.containsKey('workdir')) {
    return sessionDirectory;
  }
  final value = input['working_directory'] ?? input['workdir'];
  if (value is! String || value.trim().isEmpty) {
    throw const ToolValidationException(
        'working_directory must be a non-empty string');
  }
  return resolveToolPath(value, sessionDirectory);
}

/// Explicit invocation-only environment overrides. Managed loader, search
/// path and home variables remain owned by the sandbox configuration.
Map<String, String> processEnvironment(Map<String, dynamic> input) {
  if (!input.containsKey('env')) return const {};
  final raw = input['env'];
  if (raw is! Map ||
      raw.keys.any((key) => key is! String) ||
      raw.values.any((value) => value is! String)) {
    throw const ToolValidationException('env must be an object of strings');
  }
  final values = raw.cast<String, String>();
  for (final entry in values.entries) {
    if (!RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(entry.key) ||
        entry.value.contains('\u0000') ||
        const {
          'HOME',
          'TMPDIR',
          'TMP',
          'TEMP',
          'PATH',
          'ENV',
          'BASH_ENV',
          'SHELLOPTS',
          'BASHOPTS'
        }.contains(entry.key) ||
        entry.key.startsWith('LD_') ||
        entry.key.startsWith('DYLD_')) {
      throw ToolValidationException(
          'Invalid or managed environment variable: ${entry.key}');
    }
  }
  return Map.unmodifiable(values);
}

/// Unknown fields should never silently change an invocation's meaning.
void validateProcessFields(
    Map<String, dynamic> input, Map<String, dynamic> schema) {
  final properties = schema['properties'] as Map;
  final unknown = input.keys
      .where((key) => key != 'workdir' && !properties.containsKey(key))
      .toList();
  if (unknown.isNotEmpty)
    throw ToolValidationException(
        'Unknown process arguments: ${unknown.join(', ')}');
}
