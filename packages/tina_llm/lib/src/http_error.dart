/// One place where a non-200 HTTP response becomes a [StreamError], so
/// the three wires agree on what is terminal (authentication, a prompt
/// too large for the model), what is throttling (429, with its Retry-After
/// hint), and — for a too-large prompt — exactly what to tell the user.
///
/// A context-overflow 400 is the session's ceiling: no retry budget may
/// spend on it, so it carries `requiresUserAction` (every policy path
/// treats that as terminal) and `contextOverflowCode` as its
/// `providerCode`. The raw provider text is kept in the message, after
/// the instruction, so a log or a ticket still has the server's words.
library;

import 'dart:convert';

import 'package:tina_core/tina_core.dart';

/// Parse a `Retry-After` header (seconds form only) if present. The
/// policy's retry prefers the hint to its own backoff. (Moved here from
/// anthropic_provider.dart, which re-exports it.)
Duration? retryAfter(Map<String, String> headers) {
  final v = headers['retry-after'];
  if (v == null) return null;
  final seconds = int.tryParse(v.trim());
  return seconds == null ? null : Duration(seconds: seconds);
}

/// The error for a non-200 response whose body was read into [text].
StreamError httpStreamError({
  required int statusCode,
  required String text,
  Map<String, String> headers = const {},
}) {
  var message = 'HTTP $statusCode';
  try {
    final decoded = jsonDecode(text);
    if (decoded is Map<String, dynamic>) {
      final err = decoded['error'];
      if (err is Map<String, dynamic> && err['message'] is String) {
        message = '$message: ${err['message']}';
      } else if (decoded['message'] is String) {
        message = '$message: ${decoded['message']}';
      }
    }
  } catch (_) {
    // Non-JSON error body: the status line alone is the message.
  }
  // Classified on the whole body, not only the extracted message: a
  // gateway that answers in plain text still gets the typed failure.
  final raw = text.length > 500 ? '${text.substring(0, 500)}…' : text;
  final overflow = contextOverflowIn(text) ?? contextOverflowIn(message);
  if (overflow != null) {
    return StreamError(
        contextOverflowMessage(
            promptTokens: overflow.promptTokens,
            windowTokens: overflow.windowTokens,
            source: message == 'HTTP $statusCode' ? raw : message),
        statusCode: statusCode,
        requiresUserAction: true,
        providerCode: contextOverflowCode);
  }
  return StreamError(
    message.length > 500 ? '${message.substring(0, 500)}…' : message,
    statusCode: statusCode,
    requiresUserAction: statusCode == 401 || statusCode == 403,
    providerCode: statusCode == 429 ? 'rate_limited' : null,
    retryAfter: retryAfter(headers),
  );
}
