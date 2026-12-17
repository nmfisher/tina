/// The one real provider: Anthropic's messages API over the wire the
/// sandbox endpoint (`api.z.ai/api/anthropic`) speaks.
///
/// - The HTTP client is injected ([endpoint]); the composition root builds
///   it from `tina_io` natively. Tests replay recorded bytes; nothing here
///   opens a socket in a test, and nothing here imports `dart:io`.
/// - The token comes from the injected [environment] port or an injected
///   credential source. It is never written to a
///   file, a log, an error message, or a report. A missing token is a
///   stream error, not a crash.
/// - A stream that stops sending becomes a stream error after [stallTimeout]
///   — the stalls are real; waiting forever is not an option.
/// - Every failure — status, parse, stall, throw — surfaces as
///   [StreamError] in the stream. Nothing throws out of `send`.
library;

import 'generation_options.dart';
import 'dart:async';
import 'dart:convert';

import 'package:tina_core/tina_core.dart';

import 'http.dart';
import 'request.dart';
import 'sse.dart';

export 'http.dart';
export 'request.dart';
export 'sse.dart';

/// The Anthropic-wire provider.
final class AnthropicProvider extends LlmProvider
    implements StructuredOutputProvider, DeferredToolsProvider, PrefixCompactionProvider {
  /// Build from the environment. [tokenFrom] exists so tests can inject a
  /// fake token value without touching any environment; the default reads
  /// `TINA_LLM_TOKEN`, then `ANTHROPIC_AUTH_TOKEN` (both bearer), then
  /// `ANTHROPIC_API_KEY` (x-api-key) through [environment]. Null means
  /// every call fails closed with a clear stream error.
  AnthropicProvider({
    required String model,
    HttpEndpoint? endpoint,
    this.stallTimeout = const Duration(seconds: 300),
    this.generation = const GenerationOptions(),
    String? Function()? tokenFrom,
    this.bearerToken,
    this.deepSeekMessages = false,
    EnvironmentPort? environment,
  })  : _endpointOverride = endpoint,
        _tokenFrom = tokenFrom,
        _environment = environment,
        super(model);

  /// The messages path on the endpoint.
  static const messagesPath = '/v1/messages';

  final HttpEndpoint? _endpointOverride;
  final String? Function()? _tokenFrom;
  final EnvironmentPort? _environment;

  /// Explicit header choice for configured credentials. Null preserves the
  /// environment's auth selection and the injected-token bearer default.
  final bool? bearerToken;

  final bool deepSeekMessages;

  @override
  bool get supportsDeferredTools =>
      deepSeekMessages && model == 'deepseek-flash';

  @override
  bool get canReuseCompactionPrefix => deepSeekMessages;

  @override
  Stream<StreamEvent>? sendCompactionWithPrefix({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) =>
      canReuseCompactionPrefix
          ? send(system: system, messages: messages, tools: tools)
          : null;

  String? _env(String name) => _environment?.env(name);

  /// The default token source: name and value resolved together, so the
  /// header shape can never drift from the value. `TINA_LLM_TOKEN` and
  /// `ANTHROPIC_AUTH_TOKEN` are bearer tokens (z.ai's gateway issues
  /// these); `ANTHROPIC_API_KEY` rides `x-api-key`.
  (String?, bool) _envToken() {
    final t = _env('TINA_LLM_TOKEN');
    if (t != null && t.isNotEmpty) return (t, true);
    final b = _env('ANTHROPIC_AUTH_TOKEN');
    if (b != null && b.isNotEmpty) return (b, true);
    final k = _env('ANTHROPIC_API_KEY');
    if (k != null && k.isNotEmpty) return (k, false);
    return (null, true);
  }

  /// The resolved credential for one send: the token (null means "none
  /// found — fail closed") and whether it rides `authorization` (bearer)
  /// or `x-api-key`. A test-injected token (via `tokenFrom`) rides
  /// bearer — the shape every recorded fixture uses; without one, the
  /// injected environment is the source and knows which header its token
  /// rides.
  ({String? token, bool bearer}) _auth() {
    final injected = _tokenFrom;
    if (injected != null) {
      final t = injected();
      return (token: t, bearer: bearerToken ?? (t != null && t.isNotEmpty));
    }
    final (t, b) = _envToken();
    return (token: t, bearer: bearerToken ?? b);
  }

  /// How long a silent stream is tolerated before it is declared stalled.
  final Duration stallTimeout;
  final GenerationOptions generation;

  /// The endpoint, injected by the composition root (natively `tina_io`'s
  /// client; a fake in tests). Null means no send can happen — it fails
  /// closed with a clear stream error, like a missing token.
  HttpEndpoint? get endpoint => _endpointOverride;

  /// Close the injected endpoint, when there is one. Endpoints built by
  /// the composition root are owned through the port.
  @override
  void close() {
    _endpointOverride?.close();
  }

  @override
  Stream<StreamEvent> send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) =>
      _send(system: system, messages: messages, tools: tools);

  @override
  Stream<StreamEvent> sendStructured({
    required String system,
    required List<Message> messages,
    required JsonOutputSchema output,
  }) =>
      _send(
          system: system, messages: messages, tools: const [], output: output);

  Stream<StreamEvent> _send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
    JsonOutputSchema? output,
  }) async* {
    final (:token, :bearer) = _auth();
    if (token == null || token.isEmpty) {
      yield const StreamError(
          'no API token: set TINA_LLM_TOKEN or ANTHROPIC_AUTH_TOKEN or '
          'ANTHROPIC_API_KEY in the environment',
          providerCode: 'no_token');
      return;
    }
    final endpoint = this.endpoint;
    if (endpoint == null) {
      yield const StreamError(
          'no HTTP endpoint: the composition root must inject one '
          '(natively tina_io\'s IoHttpEndpoint)',
          providerCode: 'no_endpoint');
      return;
    }

    final prompt = deepSeekMessages && output != null
        ? '$system\nReturn JSON matching this schema: ${jsonEncode(output.schema)}'
        : system;
    final plain = requestBody(
      model: model,
      system: prompt,
      messages: messages,
      tools: tools,
      deepSeekMessages: deepSeekMessages,
      deferTools: supportsDeferredTools,
    );
    if (output != null && !deepSeekMessages) {
      plain['output_config'] = {
        'format': {'type': 'json_schema', 'schema': output.schema},
      };
    }
    // Last, over the body as it goes out: the schema counts as prompt.
    final request = generation.anthropic(plain, deepSeekMessages: deepSeekMessages);
    final body = encodeBody(request);

    HttpResponse response;
    try {
      response = await endpoint.post(
        messagesPath,
        headers: {
          'content-type': 'application/json',
          'accept': 'text/event-stream',
          // The header follows the token's shape: a bearer token
          // (TINA_LLM_TOKEN, ANTHROPIC_AUTH_TOKEN) rides `authorization`,
          // an api key rides `x-api-key`. The value came from the
          // environment; it is never logged.
          if (bearer) 'authorization': 'Bearer $token',
          if (!bearer) 'x-api-key': token,
          'anthropic-version': '2023-06-01',
        },
        body: body,
      );
    } catch (e) {
      // Connection refused, DNS, TLS: the send failed before any body.
      yield StreamError('request failed: transport error ($e)');
      return;
    }

    if (response.statusCode != 200) {
      // The body is JSON, not SSE: an error envelope. Surface its message
      // without leaking the token — only the server's own words come
      // through, truncated.
      final text = await utf8.decoder
          .bind(response.body)
          .fold(StringBuffer(), (b, c) => b..write(c))
          .then((b) => b.toString());
      var message = 'HTTP ${response.statusCode}';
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
      final requiresUserAction =
          response.statusCode == 401 || response.statusCode == 403;
      yield StreamError(
        message.length > 500 ? '${message.substring(0, 500)}…' : message,
        statusCode: response.statusCode,
        requiresUserAction: requiresUserAction,
        providerCode: response.statusCode == 429 ? 'rate_limited' : null,
        retryAfter: retryAfter(response.headers),
      );
      return;
    }

    // The happy path: an SSE body. Frames become events; a stall or a
    // body error becomes a StreamError; nothing throws out of send.
    final builder = ResponseBuilder();
    final events = <StreamEvent>[];
    final done = _Flag();
    final parser = SseParser(
      onFrame: (frame) {
        if (applyFrame(frame, builder, events)) {
          done.value = true;
          done.sawStop = true;
        }
        // An error frame ends the response too — already yielded.
        if (builder.errored) done.value = true;
      },
      onBadFrame: (problem) {
        builder.badFrame ??= problem;
      },
    );

    // The watchdog and the frame pump are coupled through `done`, so a
    // stall stops the pump and an ended body stops the watchdog.
    yield* _pump(response.body, parser, builder, events, done);
  }

  /// Decode the SSE body into events, yielding each as it is parsed, with
  /// the stall watchdog: any gap longer than [stallTimeout] between chunks
  /// ends the stream with a [StreamError] instead of waiting forever.
  Stream<StreamEvent> _pump(
    Stream<List<int>> body,
    SseParser parser,
    ResponseBuilder builder,
    List<StreamEvent> events,
    _Flag done,
  ) async* {
    final queue = StreamController<StreamEvent>(sync: true);
    final completions = StreamController<StreamEvent>(sync: true);

    // The only way events enter the queue; see pumpSse for why. Once
    // the queue is closed a terminal error already went out, and a
    // late writer drops its event instead of throwing into this
    // unawaited closure.
    void emit(StreamEvent e) {
      if (!queue.isClosed) queue.add(e);
    }

    Timer? watchdog;
    void resetWatchdog() {
      watchdog?.cancel();
      watchdog = Timer(stallTimeout, () {
        if (done.value) return;
        done.value = true;
        done.stalled = true;
        emit(StreamError('stream stalled: no bytes for $stallTimeout',
            transient: true, providerCode: 'stream_stalled'));
        queue.close();
        completions.close();
      });
    }

    // Pump the body in the background, feeding the parser and forwarding
    // mapped events; the generator consumes the queue with the watchdog
    // armed. This keeps yields incremental: a delta goes out when it
    // arrives, not when the body ends.
    unawaited(() async {
      try {
        resetWatchdog();
        await for (final chunk in body) {
          if (done.value) break;
          resetWatchdog();
          events.clear();
          parser.add(chunk);
          for (final e in events) {
            emit(e);
          }
          if (done.value) break; // message_stop seen inside onFrame
        }
        parser.finish();
        watchdog?.cancel();
        // How the body ended decides what completes the stream.
        if (done.stalled) {
          // The watchdog already delivered the stall error.
          return;
        }
        if (builder.badFrame != null) {
          // A bad frame surfaces no matter how the body ended — a clean
          // message_stop followed by junk still gets reported.
          emit(StreamError('bad frame in stream: ${builder.badFrame}'));
          return;
        }
        if (done.sawStop && !builder.errored) {
          final completion = builder.build();
          if (completion != null && !completions.isClosed) {
            completions.add(completion);
          }
          return;
        }
        if (builder.errored) {
          // The provider ended the response with an error frame; it was
          // already yielded. No completion is fabricated after it.
          return;
        }
        // The transport closed without an end: not a completion.
        emit(StreamError('stream ended before message_stop'));
      } catch (e) {
        // The watchdog may already have closed the queue with the stall
        // error; a late transport failure must not throw into this
        // unawaited closure.
        emit(StreamError('stream failed: $e'));
      } finally {
        watchdog?.cancel();
        await queue.close();
        await completions.close();
      }
    }());

    await for (final e in queue.stream) {
      yield e;
    }
    // Whatever the reason the queue closed, the completions controller
    // closed with it — empty unless a clean stop built one.
    await for (final e in completions.stream) {
      yield e;
    }
  }
}

/// State shared between the watchdog and the frame pump: stop pumping,
/// why, and whether the wire said goodbye.
final class _Flag {
  bool value = false;
  bool sawStop = false;
  bool stalled = false;
}

/// Parse a `Retry-After` header (seconds form only) if present.
Duration? retryAfter(Map<String, String> headers) {
  final v = headers['retry-after'];
  if (v == null) return null;
  final seconds = int.tryParse(v.trim());
  return seconds == null ? null : Duration(seconds: seconds);
}
