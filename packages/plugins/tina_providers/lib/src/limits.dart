/// Persisted limits have no terminal, filesystem or provider dependency.
final class RequestLimits {
  const RequestLimits(
      {this.globalTokens = 0,
      this.sessionTokens = 0,
      this.turnTokens = 0,
      this.requestTokens = 0,
      this.childTokens = 0,
      this.childDepth = 3,
      this.childConcurrency = 3,
      this.requestsPerMinute = 0,
      this.minIntervalMs = 0,
      this.maxConcurrent = 4,
      this.rateLimitRetries = 5,
      this.serverErrorRetries = 2,
      this.emptyResponseRetries = 2});
  final int globalTokens, sessionTokens, turnTokens, requestTokens, childTokens;
  final int childDepth,
      childConcurrency,
      requestsPerMinute,
      minIntervalMs,
      maxConcurrent;

  /// Extra attempts a pre-publication HTTP 429 may take with backoff,
  /// on its own per-turn budget (see provider_policy.dart). 0 disables
  /// the retry loop: a 429 is terminal immediately.
  final int rateLimitRetries;

  /// Extra attempts a pre-publication HTTP 5xx (520, 502, 503, …) may
  /// take with backoff, on its own per-request budget (see
  /// provider_policy.dart). 0 disables the loop: a 5xx fails over or
  /// surfaces immediately.
  final int serverErrorRetries;

  /// Extra attempts an EMPTY completion may take — a response that ended
  /// cleanly (stop / DONE) with no text, no reasoning and no tool call —
  /// on its own per-request budget, separate from the 429 budget and the
  /// shared reasoning/output-limit recovery. The same request is resent:
  /// the provider may serve a different sample. After the budget the turn
  /// FAILS with the wire's diagnostic; it never ends as a blank reply. 0
  /// disables the retries: the first empty completion is terminal (still
  /// loud).
  final int emptyResponseRetries;

  factory RequestLimits.fromMap(Map<String, dynamic> values) {
    int read(String key, [int fallback = 0]) {
      final value = values[key];
      if (value == null) return fallback;
      if (value is! int || value < 0)
        throw FormatException('limits.$key must be a nonnegative integer');
      return value;
    }

    return RequestLimits(
        globalTokens: read('max_global_tokens'),
        sessionTokens: read('max_session_tokens'),
        turnTokens: read('max_turn_tokens'),
        requestTokens: read('max_request_tokens'),
        childTokens: read('max_sub_agent_tokens'),
        childDepth: read('max_sub_agent_depth', 3),
        childConcurrency: read('max_sub_agent_concurrency', 3),
        requestsPerMinute: read('requests_per_minute'),
        minIntervalMs: read('min_request_interval_ms'),
        maxConcurrent: read('max_concurrent_requests', 4),
        rateLimitRetries: read('rate_limit_retries', 5),
        serverErrorRetries: read('server_error_retries', 2),
        emptyResponseRetries: read('empty_response_retries', 2));
  }
}
