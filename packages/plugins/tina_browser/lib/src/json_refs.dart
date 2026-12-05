/// Reading decoded CDP JSON without `as` casts.
///
/// `jsonDecode` hands back `dynamic`; reaching two levels deep with casts
/// would sprinkle `as Map<String, dynamic>` through the transport. Every
/// accessor here takes the value as `Object?` and narrows with a pattern,
/// so a malformed payload degrades to a fallback instead of throwing where
/// the cast would.
library;

/// The value as a JSON object, or null when it is anything else.
Map<String, Object?>? jsonMap(Object? value) =>
    value is Map<String, Object?> ? value : null;

/// The value as a JSON array, or null when it is anything else.
List<Object?>? jsonList(Object? value) => value is List<Object?> ? value : null;

/// The value as a string, or [fallback] when it is anything else.
String jsonString(Object? value, [String fallback = '']) =>
    value is String ? value : fallback;

/// The value as an integer, or [fallback] when it is anything else.
int jsonInt(Object? value, [int fallback = 0]) =>
    value is int ? value : fallback;

/// The value as a boolean, or [fallback] when it is anything else.
bool jsonBool(Object? value, [bool fallback = false]) =>
    value is bool ? value : fallback;

/// The value as a double (integers included), or [fallback].
double jsonDouble(Object? value, [double fallback = 0]) => switch (value) {
      final double d => d,
      final int i => i.toDouble(),
      _ => fallback,
    };

/// `map[key]` narrowed to a JSON object.
Map<String, Object?>? fieldMap(Map<String, Object?>? map, String key) =>
    jsonMap(map?[key]);

/// `map[key]` narrowed to a string.
String fieldString(Map<String, Object?>? map, String key,
        [String fallback = '']) =>
    jsonString(map?[key], fallback);

/// `map[key]` narrowed to an integer.
int fieldInt(Map<String, Object?>? map, String key, [int fallback = 0]) =>
    jsonInt(map?[key], fallback);
