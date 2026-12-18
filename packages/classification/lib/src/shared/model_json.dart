/// One JSON object out of a model's answer, wherever the model put it.
///
/// The classification layer asks for JSON (a schema rides every request)
/// and validates the reply strictly. Endpoints in JSON mode are
/// documented to return a valid JSON object, but models still wrap:
/// Mistral's fence their JSON (```json … ```), others open with a line
/// of prose ("Here is the decision: …"). A strict `jsonDecode` of the
/// whole answer then fails — and with the permission classifier, every
/// auto-approval fails with it.
///
/// The rule here is deliberately narrow: the answer must carry exactly
/// ONE JSON object, bare, fenced or embedded in prose. No object, or
/// more than one, is ambiguous, and ambiguity is never resolved by
/// picking — a model that shows an example and then the decision has
/// two objects, and choosing between them would be a guess with a
/// permission behind it. What comes back is parsed, not trusted: the
/// caller's own shape validation still decides.
library;

import 'dart:convert';

/// The one JSON object in [text], or null when there is none or several.
Map<String, dynamic>? modelJsonObject(String text) {
  if (text.length > 65536) return null;
  final trimmed = text.trim();
  if (trimmed.isEmpty) return null;
  final whole = _object(trimmed);
  if (whole != null) return whole;
  // Not a bare object: collect every top-level `{…}` span, skipping
  // braces inside strings, and keep the ones that parse as objects.
  final found = <Map<String, dynamic>>[];
  var i = 0;
  while (i < trimmed.length) {
    if (trimmed.codeUnitAt(i) != 0x7b /* { */) {
      i++;
      continue;
    }
    final end = _objectEnd(trimmed, i);
    if (end == null) break; // never closed: nothing later can be whole
    final value = _object(trimmed.substring(i, end + 1));
    if (value != null) found.add(value);
    i = end + 1;
  }
  return found.length == 1 ? found.single : null;
}

Map<String, dynamic>? _object(String source) {
  try {
    final value = jsonDecode(source);
    return value is Map<String, dynamic> ? value : null;
  } on FormatException {
    return null;
  }
}

/// The index of the `}` closing the `{` at [start], or null.
int? _objectEnd(String text, int start) {
  var depth = 0;
  var inString = false;
  for (var i = start; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    if (inString) {
      if (code == 0x5c /* \ */) {
        i++; // the escaped character, whatever it is
      } else if (code == 0x22 /* " */) {
        inString = false;
      }
      continue;
    }
    switch (code) {
      case 0x22:
        inString = true;
      case 0x7b:
        depth++;
      case 0x7d:
        depth--;
        if (depth == 0) return i;
    }
  }
  return null;
}
