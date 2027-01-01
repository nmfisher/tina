import 'dart:async';
import 'package:tina_host/tina_host.dart';
import 'dart:math' as math;
import 'package:tina_engine_2/tina_engine_2.dart';
import 'limits.dart';

/// Connection-phase transport backoff (DNS outages, refused/reset
/// sockets): retries of the SAME member, before any pool failover —
/// a network failure is usually machine-wide, so failing over would
/// only burn the pool. HTTP-level failures (429/5xx) never take this
/// path; they have their own retry loops (429 and 5xx) and keep the
/// cooldown gate and pool behavior.
const int transportRetryLimit = 15;

/// The first retry waits ~1s; each next wait doubles, capped here.
const Duration transportBackoffFirst = Duration(seconds: 1);
const Duration transportBackoffCap = Duration(seconds: 60);

/// Worst case before surfacing: 1+2+4+8+16+32+60×9 ≈ 10 minutes.
const Duration transportBackoffWorstCase = Duration(seconds: 603);

/// Extra attempts a pre-publication HTTP 429 may take on its OWN budget,
/// separate from the one shared per-turn recovery (output_limit /
/// stream_stalled). A rate limit is throttling, not a broken response:
/// it retries with backoff without spending the recovery other failures
/// need. 0 (the `rate_limit_retries` setting) disables the loop — a 429
/// is terminal immediately.
const int rateLimitRetryLimit = 5;

/// The first 429 retry waits ~1s; each next wait doubles, capped here
/// (same schedule shape as the transport path).
const Duration rateLimitBackoffFirst = Duration(seconds: 1);
const Duration rateLimitBackoffCap = Duration(seconds: 60);

/// Worst case cumulative 429 wait at the default budget: the schedule
/// contributes 1+2+4+8+16 = 31s (5 extra attempts), and each 429 also
/// applies a gate cooldown capped at 60s — 5×60 = 300s — so the
/// wall-clock envelope is ~5 minutes (331s of waiting at the extremes).
/// The wall-clock cap below enforces the envelope: a retry whose wait
/// would push the cumulative total past it surfaces instead.
const Duration rateLimitBackoffWorstCase = Duration(minutes: 5);

/// Extra attempts a pre-publication HTTP 5xx (520, 502, 503, …) may
/// take on its OWN per-request budget, with backoff, before the error
/// fails over or surfaces. A gateway/server error is usually transient,
/// so a single-member pool retries the same request instead of ending
/// the turn on the first failure. Separate from the 429 budget, the
/// empty-completion budget and the shared recovery. 0 (the
/// `server_error_retries` setting) disables the loop: a 5xx is terminal
/// (or fails over) immediately.
const int serverErrorRetryLimit = 2;

/// The first 5xx retry waits ~1s; each next wait doubles, capped here
/// (same schedule shape as the 429 and transport paths).
const Duration serverErrorBackoffFirst = Duration(seconds: 1);
const Duration serverErrorBackoffCap = Duration(seconds: 30);

/// Worst case cumulative 5xx wait before surfacing (at the default
/// budget: 1+2 = 3s).
const Duration serverErrorBackoffWorstCase = Duration(minutes: 3);

/// Extra attempts an EMPTY completion may take on its OWN per-request
/// budget: a response that ended cleanly (finish_reason=stop / DONE) with
/// no text, no reasoning and no tool call — the failure behind a headless
/// run that "just stopped". Distinct from reasoning-only output (which
/// has the shared reasoning recovery) and from output-limit truncation
/// (finish_reason=length/max_tokens). The same request is resent — the
/// provider may serve a different sample — with no injected instruction;
/// after the budget the turn FAILS with the wire's diagnostic instead of
/// ending as a blank reply. 0 (the `empty_response_retries` setting)
/// makes the first empty completion terminal, still loud.
const int emptyResponseRetryLimit = 2;

/// Whether [error] is a CONNECTION-PHASE transport failure: the
/// request never produced response bytes — host lookup, socket
/// errors, connection refused/reset, TLS handshake. Detected by the
/// error's own text (this file compiles where `dart:io` types do not
/// exist, and every dart:io transport error names itself in
/// `toString`). StreamError events are the HTTP/semantic layer and
/// are never connection-phase.
bool isConnectionPhaseTransportFailure(Object error) {
  if (error is StreamError) return false;
  if (error is TimeoutException) return true;
  final text = error.toString();
  return text.contains('SocketException') ||
      text.contains('Failed host lookup') ||
      text.contains('Connection refused') ||
      text.contains('Connection reset') ||
      text.contains('Network is unreachable') ||
      text.contains('Connection terminated') ||
      text.contains('HttpException') ||
      text.contains('HandshakeException') ||
      text.contains('ClientException') ||
      text.contains('Connection closed');
}

final math.Random _transportRandomInstance = math.Random();

/// Human-friendly total for the surfaced ceiling error.
String _minutesAndSeconds(Duration total) {
  final minutes = total.inMinutes;
  final seconds = total.inSeconds % 60;
  if (minutes == 0) return '${total.inSeconds}s';
  if (seconds == 0) return '$minutes minute${minutes == 1 ? '' : 's'}';
  return '$minutes minute${minutes == 1 ? '' : 's'} $seconds s';
}

/// Waits out [delay], or resolves false the moment [aborted] fires
/// (cancellation wins). The policy's backoff sleeps through this
/// seam; tests inject a fake clock so nothing really sleeps.
typedef TransportWait = Future<bool> Function(
    Duration delay, Future<void> aborted);

Future<bool> _realTransportWait(Duration delay, Future<void> aborted) async {
  final elapsed = Completer<bool>();
  final timer = Timer(delay, () => elapsed.complete(true));
  final subscription = aborted.whenComplete(() {
    if (!elapsed.isCompleted) elapsed.complete(false);
  });
  try {
    return await elapsed.future;
  } finally {
    timer.cancel();
    // ignore: unawaited_futures
    subscription;
  }
}

/// A configured endpoint. All sessions using its key share the launch gate.
final class ProviderTarget {
  const ProviderTarget(
      {required this.id,
      required this.create,
      this.minInterval = Duration.zero,
      this.maxConcurrent = 4,
      this.gateKey});
  final String id;
  final String? gateKey;
  final LlmProvider Function() create;
  final Duration minInterval;
  final int maxConcurrent;
}

/// Policy is a plugin; the loop only sees ordinary providers and turn hooks.
final class ProviderPolicyPlugin extends AgentPlugin implements ModelAccess {
  ProviderPolicyPlugin(
      {required this.targets,
      this.limits = const RequestLimits(),
      this.contextWindowOf,
      this.transportWait = _realTransportWait,
      this.transportJitter})
      : _globalGate = LaunchGate(
            interval: limits.requestsPerMinute == 0
                ? Duration.zero
                : Duration(
                    microseconds: (60000000 / limits.requestsPerMinute).ceil()),
            maxConcurrent: 0);
  final List<ProviderTarget> Function(String model) targets;
  RequestLimits limits;

  /// The active model's context window in tokens, or null when the
  /// composition cannot resolve it. A request whose estimated size
  /// exceeds it is refused BEFORE any round-trip, as the same typed
  /// overflow failure a provider's too-large 400 becomes: the session's
  /// context is full either way, and no retry can fix it. The compaction
  /// plugin, when mounted, gets its chance first — it compacts at the
  /// model-call boundary — so this guard sees only requests nothing
  /// could shrink.
  final int? Function(String model)? contextWindowOf;

  /// Backoff waits (tests inject a fake clock so nothing really
  /// sleeps) and the jitter source (uniform in [0,1); null uses a
  /// real random).
  final TransportWait transportWait;
  final double Function()? transportJitter;
  final _gates = <String, LaunchGate>{};
  final LaunchGate _globalGate;
  final _main = _Spend();
  final _global = _Spend();
  final _providers = <_PolicyProvider>{};
  int _configurationRevision = 0;

  /// Rebuild endpoint clients before their next request without losing spend
  /// or interrupting an existing response. The targets callback reads config.
  void refreshConfiguration() => _configurationRevision++;

  /// Update policy without resetting spend, active requests or queued work.
  void updateLimits(RequestLimits next) {
    limits = next;
    _globalGate.configure(
        interval: next.requestsPerMinute == 0
            ? Duration.zero
            : Duration(
                microseconds: (60000000 / next.requestsPerMinute).ceil()),
        maxConcurrent: 0);
  }

  /// Reported provider spend, including calls in the current turn.
  int get sessionTokens => _main.total;
  int get sessionEstimatedTokens => _main.estimated;
  int get globalTokens => _global.total;
  int get globalEstimatedTokens => _global.estimated;
  AgentLoop? _loop;
  String _turnId = '';

  int _rotation = 0;
  bool _closed = false;
  @override
  String get id => 'tina/providers';
  @override
  int get order => 0;
  @override
  void onInput(TurnContext c) {
    _main.turn = 0;
    _turnId = c.input.id;
  }

  @override
  void mountOn(AgentLoop loop) {
    _loop = loop;
    final recordedTurns = <String>{};
    for (final entry in loop.log.whereType<UsageRecordedEntry>()) {
      if (!entry.child) recordedTurns.add(entry.turnId);
      _add(entry.child ? _Spend() : _main, _tokens(entry.usage),
          entry.estimatedTokens);
    }
    for (final entry in loop.log.whereType<TurnEndedEntry>()) {
      if (!recordedTurns.contains(entry.turnId)) {
        _add(_main, _tokens(entry.usage), 0);
      }
    }
  }

  LlmProvider mainProvider(String model) => _build(model, _main, false);
  LlmProvider childProvider(String model) => _build(model, _Spend(), true);
  LlmProvider _build(String model, _Spend spend, bool child) {
    if (_closed) throw StateError('provider policy is closed');
    final choices = targets(model);
    if (choices.isEmpty)
      throw ArgumentError('provider pool must contain a member');
    final provider = _PolicyProvider(model, this, choices, spend, child);
    _providers.add(provider);
    return provider;
  }

  String? _refusal(_Spend spend, bool child, int inputEstimate) {
    final cap = child ? limits.childTokens : limits.sessionTokens;
    if (limits.globalTokens > 0 && _global.combined >= limits.globalTokens)
      return 'global token budget exhausted';
    if (cap > 0 && spend.combined >= cap)
      return '${child ? 'subagent' : 'session'} token budget exhausted';
    if (!child && limits.turnTokens > 0 && spend.turn >= limits.turnTokens)
      return 'turn token budget exhausted';
    if (limits.requestTokens > 0 && inputEstimate > limits.requestTokens)
      return 'estimated request input ($inputEstimate tokens) exceeds max_request_tokens (${limits.requestTokens})';
    return null;
  }

  static int _tokens(EntryUsage u) =>
      u.inputTokens +
      u.outputTokens +
      u.cacheCreationInputTokens +
      u.cacheReadInputTokens;

  void _add(_Spend spend, int measured, int estimated) {
    spend.total += measured;
    spend.estimated += estimated;
    spend.turn += measured + estimated;
    _global.total += measured;
    _global.estimated += estimated;
  }

  void _book(_Spend spend, bool child, String turnId, TokenUsage usage,
      {required String model,
      required String providerTarget,
      required String purpose,
      required int elapsedMs}) {
    final value = EntryUsage.fromTokens(usage);
    final estimated = usage.estimated ? _tokens(value) : 0;
    final measured = usage.estimated ? const EntryUsage() : value;
    _add(spend, _tokens(measured), estimated);
    _loop?.recordUsage(UsageRecordedEntry(
        turnId: turnId,
        usage: measured,
        estimatedTokens: estimated,
        child: child,
        model: model,
        providerTarget: providerTarget,
        purpose: purpose,
        elapsedMs: elapsedMs,
        at: DateTime.now().toUtc().toIso8601String()));
  }

  @override
  void closeSession() {
    if (_closed) return;
    _closed = true;
    for (final provider in _providers.toList()) {
      provider.close();
    }
    for (final gate in _gates.values) {
      gate.close();
    }
    _globalGate.close();
  }
}

final class _Spend {
  int total = 0;
  int estimated = 0;
  int get combined => total + estimated;
  int turn = 0;
}

/// The failure a wire that delivers its empty reply as a COMPLETION with
/// no usable blocks becomes at the policy: the OpenAI-compatible wire's
/// own shape for `[DONE]` with nothing in it — model, finish reason,
/// requested output limit (when the wire reported one), usage and
/// reasoning. A completion held as empty never saw a reasoning delta
/// (reasoning observed classifies as reasoning-only), so its chars are
/// known to be zero; the diagnostic's usage is the attempt's, already
/// booked — the error carries none, like every other terminal here.
StreamError _emptyCompletionError(String model, MessageComplete completion) {
  final usage = completion.usage;
  final limit = completion.diagnostics?.outputLimit;
  return StreamError(
      '$model returned an empty response '
      '(finish_reason=${completion.stopReason}, '
      'requested max_output=${limit ?? 'unknown'}, '
      'usage input=${usage?.inputTokens ?? 'unknown'} '
      'output=${usage?.outputTokens ?? 'unknown'}, reasoning chars=0).',
      providerCode: 'empty_completion',
      transient: true);
}

final class _PolicyProvider extends LlmProvider
    implements StructuredOutputProvider, PrefixCompactionProvider, DeferredToolsProvider {
  _PolicyProvider(
      super.model, this.policy, this.targets, this.spend, this.child) {
    _configurationRevision = policy._configurationRevision;
    try {
      for (final target in targets) {
        _members.putIfAbsent(target.id, target.create);
      }
    } catch (_) {
      for (final member in _members.values) {
        member.close();
      }
      rethrow;
    }
  }
  final ProviderPolicyPlugin policy;
  List<ProviderTarget> targets;
  late int _configurationRevision;
  final _Spend spend;
  final bool child;
  final _members = <String, LlmProvider>{};
  final _cancellations = <void Function()>{};
  bool _closed = false;

  @override
  bool get supportsDeferredTools {
    if (_closed || targets.length != 1 ||
        _configurationRevision != policy._configurationRevision) return false;
    return switch (_members[targets.single.id]) {
      DeferredToolsProvider(:final supportsDeferredTools) => supportsDeferredTools,
      _ => false,
    };
  }

  @override
  bool get canReuseCompactionPrefix {
    if (_closed ||
        targets.length != 1 ||
        _configurationRevision != policy._configurationRevision) return false;
    return switch (_members[targets.single.id]) {
      PrefixCompactionProvider(:final canReuseCompactionPrefix) =>
        canReuseCompactionPrefix,
      _ => false,
    };
  }

  @override
  Stream<StreamEvent>? sendCompactionWithPrefix({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
  }) {
    if (!canReuseCompactionPrefix) return null;
    return _send(
        system: system,
        messages: messages,
        tools: tools,
        compactionRevision: _configurationRevision);
  }

  void _refreshConfiguration() {
    if (_configurationRevision == policy._configurationRevision ||
        _cancellations.length > 1) return;
    final nextTargets = policy.targets(model);
    if (nextTargets.isEmpty) throw StateError('provider pool has no members');
    final nextMembers = <String, LlmProvider>{};
    try {
      for (final target in nextTargets) {
        nextMembers.putIfAbsent(target.id, target.create);
      }
    } catch (_) {
      for (final member in nextMembers.values) {
        member.close();
      }
      rethrow;
    }
    for (final member in _members.values) {
      member.close();
    }
    _members
      ..clear()
      ..addAll(nextMembers);
    targets = nextTargets;
    _configurationRevision = policy._configurationRevision;
  }

  @override
  Stream<StreamEvent> send(
          {required String system,
          required List<Message> messages,
          required List<ToolSchema> tools}) =>
      _send(system: system, messages: messages, tools: tools);

  @override
  Stream<StreamEvent> sendStructured({
    required String system,
    required List<Message> messages,
    required JsonOutputSchema output,
  }) =>
      _send(
          system: system, messages: messages, tools: const [], schema: output);

  Stream<StreamEvent> _send({
    required String system,
    required List<Message> messages,
    required List<ToolSchema> tools,
    JsonOutputSchema? schema,
    int? compactionRevision,
  }) {
    final cancelled = Completer<void>();
    StreamSubscription<StreamEvent>? upstream;
    void Function()? release;
    var live = true;
    void Function()? settleActive;
    final turnId = policy._turnId;
    final purpose = providerRequestPurpose ?? (child ? 'child' : 'agent');
    void cancel() {
      if (!live) return;
      live = false;
      try {
        settleActive?.call();
      } finally {
        cancelled.complete();
        release?.call();
        release = null;
        unawaited(upstream?.cancel().catchError((Object _) {}));
      }
    }

    late StreamController<StreamEvent> output;
    Future<void> run() async {
      try {
        if (compactionRevision != null &&
            compactionRevision != policy._configurationRevision) {
          output.add(const StreamError('provider changed before compaction'));
          return;
        }
        // A running stream keeps its original clients; subsequent requests pick
        // up saved configuration, including requests within a multi-step turn.
        _refreshConfiguration();
        final targets = this.targets;
        // The same gauge the compaction plugin's triggers use — one
        // function, so the trigger and this refusal can never disagree
        // about whether a request fits the window.
        final estimate = estimateRequestTokensUtf8For(
            system: system,
            messages: messages,
            tools: tools,
            schema: schema?.schema);
        final start = policy._rotation++ % targets.length;
        // At most one extra attempt for a response that produced only reasoning.
        var recovered = false;
        var recoveryInstruction = '';
        // The 429 budget is per TURN and separate from the shared recovery:
        // consecutive 429s double the backoff, and the cumulative wait is
        // capped so a throttled turn surfaces instead of hanging.
        var rateLimitRetries = 0;
        var rateLimitWaited = Duration.zero;
        // The 5xx budget is per REQUEST (one send), like the 429 budget
        // above, and separate from it and from the shared recovery.
        var serverErrorRetries = 0;
        var serverErrorWaited = Duration.zero;
        // The empty-completion budget is per REQUEST (one send), like the
        // 429 budget above, and separate from both it and the shared
        // recovery: a 429 never spends it, and an empty completion never
        // spends theirs.
        var emptyRetries = 0;
        var attempts = targets.length;
        // Ordinary failover walks start, start + 1, … . Recovery loops that
        // continue here advance this cursor explicitly. Only the 5xx loop
        // leaves it on the last member, as docs/engine2-config.md specifies;
        // a later 429/stall/empty retry must still rotate normally.
        var nextTarget = start;
        pool:
        for (var attempt = 0; attempt < attempts && live; attempt++) {
          final targetIndex = nextTarget % targets.length;
          nextTarget++;
          final target = targets[targetIndex];
          final provider = _members.putIfAbsent(target.id, target.create);
          if (schema != null && provider is! StructuredOutputProvider) {
            if (attempt + 1 == attempts) {
              output.add(const StreamError(
                  'provider does not support structured output',
                  providerCode: 'structured_output_unsupported'));
              return;
            }
            continue pool;
          }
          // Connection-phase transport backoff: a machine-wide outage
          // keeps retrying THIS member — pool failover would only burn
          // the pool on a network that is down everywhere. HTTP-level
          // failures never enter this loop (no transport cause).
          var transportRetries = 0;
          var transportWaited = Duration.zero;
          StreamError? error;
          var published = false;
          var reasoned = false;
          // A clean completion with nothing usable, held back from the
          // consumer until the stream ends: a retry must not publish it
          // (the engine would end the turn as a blank reply), and the
          // budget's end turns it into the failure below.
          MessageComplete? empty;
          final gate = policy._gates.putIfAbsent(
              target.gateKey ?? target.id,
              () => LaunchGate(
                  interval: target.minInterval,
                  maxConcurrent: target.maxConcurrent));
          gate.configure(
              interval: target.minInterval,
              maxConcurrent: target.maxConcurrent);
          // The connection-phase retry cycle: one iteration = one full
          // request attempt on THIS member. A transport failure that
          // published nothing loops here with backoff instead of
          // falling over to the next pool member.
          while (live) {
            published = false;
            reasoned = false;
            empty = null;
            final attemptWatch = Stopwatch()..start();
            if (gate.waiting)
              output
                  .add(StreamNotice('Waiting for ${target.id} request slot…'));
            release = await gate.acquire(cancelled.future);
            if (!live || release == null) return;
            final releaseGlobal =
                await policy._globalGate.acquire(cancelled.future);
            if (!live || releaseGlobal == null) return;
            releaseGlobal();
            final refusal = policy._refusal(spend, child, estimate);
            if (refusal != null) {
              output.add(StreamError(refusal, requiresUserAction: true));
              return;
            }
            // Projected overflow: the request cannot fit the model's
            // window, so it is not sent. Terminal like the provider's
            // own 400 — never failed over, never retried.
            final window = policy.contextWindowOf?.call(model);
            if (window != null && window > 0 && estimate > window) {
              output.add(StreamError(
                  contextOverflowMessage(
                      promptTokens: estimate,
                      windowTokens: window,
                      estimated: true,
                      source: 'projected before sending: about $estimate '
                          'tokens against a window of $window; nothing was sent'),
                  providerCode: contextOverflowCode,
                  requiresUserAction: true));
              return;
            }
            final done = Completer<void>();
            var complete = false;
            StreamError? failure;
            Object? transportCause;
            var booked = false;
            void settle([TokenUsage? usage]) {
              if (booked) return;
              booked = true;
              policy._book(
                  spend,
                  child,
                  turnId,
                  usage ??
                      TokenUsage(
                          inputTokens: estimate,
                          outputTokens: 0,
                          estimated: true),
                  model: model,
                  providerTarget: target.id,
                  purpose: purpose,
                  elapsedMs: attemptWatch.elapsedMilliseconds);
            }

            settleActive = settle;
            final prompt = system + recoveryInstruction;
            final stream = switch ((compactionRevision, schema)) {
              (int(), _) => (provider as PrefixCompactionProvider)
                  .sendCompactionWithPrefix(
                      system: prompt, messages: messages, tools: tools),
              (_, final JsonOutputSchema output) =>
                (provider as StructuredOutputProvider).sendStructured(
                    system: prompt, messages: messages, output: output),
              _ =>
                provider.send(system: prompt, messages: messages, tools: tools),
            };
            if (stream == null) {
              settleActive = null;
              output.add(const StreamError(
                  'provider cannot reuse the compaction prefix'));
              return;
            }
            upstream = stream.listen((event) {
              if (!live || done.isCompleted) return;
              try {
                if (event is StreamError) {
                  settle(event.usage);
                  failure = event;
                } else if (event is MessageComplete) {
                  complete = true;
                  settle(event.usage ?? TokenUsage.zero);
                  if (classifyEmptyCompletion(event.content, event.stopReason,
                          reasoningObserved: reasoned) ==
                      EmptyCompletionCause.transient) {
                    // A clean stop with nothing usable: held back, not
                    // published — the empty-completion budget below
                    // either resends or fails the turn with a diagnostic.
                    // Reasoning observed makes it reasoning-only (the
                    // shared recovery's), length/max_tokens makes it an
                    // output limit: neither is ever held here.
                    empty = event;
                  } else {
                    published = true;
                    output.add(event);
                  }
                } else {
                  if (event is TextDelta || event is ToolCallStart) {
                    published = true;
                  }
                  if (event is ReasoningDelta) reasoned = true;
                  output.add(event);
                }
              } catch (error) {
                failure = StreamError('usage recording failed: $error',
                    requiresUserAction: true);
                if (!done.isCompleted) done.complete();
                unawaited(upstream?.cancel().catchError((Object _) {}));
              }
            }, onDone: () {
              if (!done.isCompleted) done.complete();
            }, onError: (Object error) {
              transportCause = error;
              failure = StreamError('provider transport failed: $error',
                  transient: true);
              if (!done.isCompleted) done.complete();
            }, cancelOnError: true);
            await Future.any([done.future, cancelled.future]);
            settle();
            settleActive = null;
            release?.call();
            release = null;
            if (!live) return;
            // A copy promotes: `empty` itself is written in the listener.
            final held = empty;
            error = failure ??
                (complete
                    ? (held == null ? null : _emptyCompletionError(model, held))
                    : const StreamError(
                        'provider stream ended without completion',
                        transient: true));
            if (error == null) return;
            final cause = transportCause;
            final connectionPhase = !published &&
                !error.requiresUserAction &&
                cause != null &&
                isConnectionPhaseTransportFailure(cause);
            if (connectionPhase && transportRetries < transportRetryLimit) {
              // Exponential backoff with jitter: 1s doubling to a 60s
              // cap, 50–100% of the base. One collapsed notice per
              // retry keeps the terminal current without spamming.
              final base = transportBackoffFirst * (1 << transportRetries);
              final capped =
                  base > transportBackoffCap ? transportBackoffCap : base;
              final u = policy.transportJitter?.call() ??
                  _transportRandomInstance.nextDouble();
              final delay = Duration(
                  milliseconds:
                      (capped.inMilliseconds * (0.5 + 0.5 * u)).round());
              transportRetries++;
              transportWaited += delay;
              output.add(StreamNotice('still no network — attempt '
                  '${transportRetries + 1}/${transportRetryLimit + 1} '
                  'next in ~${delay.inSeconds}s'));
              final waited =
                  await policy.transportWait(delay, cancelled.future);
              if (!waited || !live) return; // cancellation wins
              continue; // same member, full request path again
            }
            if (connectionPhase) {
              // The ceiling: nothing published, so nothing is lost, but
              // the network stayed down — surface and let the turn be
              // re-prompted when connectivity returns.
              output.add(StreamError(
                  'network unreachable: ${transportRetryLimit + 1} attempts '
                  'over ~${_minutesAndSeconds(transportWaited)} kept failing '
                  '(${failure?.error ?? cause}); nothing was published. The '
                  'network appears to be down — re-prompt the turn once '
                  'connectivity returns.'));
              return;
            }
            break; // not connection-phase: HTTP/pool handling below
          }
          if (error == null) return;
          if (error.statusCode == 429 || error.statusCode == 503)
            gate.cooldown(error.retryAfter ?? const Duration(seconds: 1));
          // Dedicated 429 loop (owner directive): a pre-publication rate
          // limit retries with backoff on its OWN per-turn budget — it
          // never spends the shared recovery, and the shared path below
          // no longer counts 429 as retryable. The cooldown above still
          // applies on every 429, so pool rotation keeps skipping the
          // throttled member.
          if ((error.statusCode == 429 ||
                  (error.statusCode == null &&
                      error.providerCode == 'rate_limited')) &&
              !published &&
              !error.requiresUserAction) {
            final limit = policy.limits.rateLimitRetries;
            if (limit > 0 && rateLimitRetries < limit) {
              // Same schedule shape as the transport path: 1s doubling
              // to a 60s cap, 50–100% jitter; a server Retry-After hint
              // takes precedence over the scheduled base.
              final base = rateLimitBackoffFirst * (1 << rateLimitRetries);
              final capped =
                  base > rateLimitBackoffCap ? rateLimitBackoffCap : base;
              final hint = error.retryAfter;
              final floor = hint != null && hint > capped ? hint : capped;
              final u = policy.transportJitter?.call() ??
                  _transportRandomInstance.nextDouble();
              final delay = Duration(
                  milliseconds:
                      (floor.inMilliseconds * (0.5 + 0.5 * u)).round());
              if (rateLimitWaited + delay > rateLimitBackoffWorstCase) {
                output.add(StreamError(
                    'rate limited: ${rateLimitRetries + 1} attempts over '
                    '~${_minutesAndSeconds(rateLimitWaited)} kept failing '
                    '(${error.error}); the ~5 minute retry budget is spent. '
                    'Re-prompt the turn once the rate limit clears.'));
                return;
              }
              rateLimitRetries++;
              rateLimitWaited += delay;
              output.add(StreamNotice('rate limited - attempt '
                  '${rateLimitRetries + 1}/${limit + 1}, '
                  'next in ~${delay.inSeconds}s'));
              final waited =
                  await policy.transportWait(delay, cancelled.future);
              if (!waited || !live) return; // cancellation wins
              // Extend the pool walk; never cancel members not tried yet.
              attempts = math.max(attempts, attempt + 2);
              continue pool; // rotation unchanged; the cooldown gates the member
            }
            // Exhausted (or disabled): terminal, naming the attempts used
            // and the total waited.
            output.add(StreamError(
                'rate limited: ${rateLimitRetries + 1} attempts over '
                '~${_minutesAndSeconds(rateLimitWaited)} kept failing '
                '(${error.error}). Re-prompt the turn once the rate limit '
                'clears.'));
            return;
          }
          final retryable = error.transient ||
              (error.statusCode ?? 0) >= 500;
          final recoverable = !published &&
              !error.requiresUserAction &&
              (retryable || error.providerCode == 'output_limit');
          if (recoverable && reasoned && !recovered) {
            recovered = true;
            attempts = math.max(attempts, attempt + 2);
            if (error.providerCode == 'output_limit') {
              recoveryInstruction =
                  '\nThe previous attempt exhausted its output budget during reasoning. '
                  'Keep reasoning brief and proceed directly to the next tool call or final answer.';
            }
            output.add(const ReasoningEnd(complete: false));
            output.add(StreamNotice(
                '${error.error} Retrying once before any answer or tool call.'));
            continue pool;
          }
          // Mid-stream stall recovery (commit 32): a stream that already
          // published deltas is no longer terminal on stall — the
          // partial output stands and ONE continuation attempt resumes
          // from where the response left off. One recovery per turn
          // TOTAL, shared with the reasoning/output_limit recovery
          // above: whichever fires first consumes the budget, and a
          // second stall in the same turn is terminal like any other
          // error.
          if (error.providerCode == 'stream_stalled' &&
              published &&
              !error.requiresUserAction &&
              !recovered) {
            recovered = true;
            attempts = math.max(attempts, attempt + 2);
            recoveryInstruction =
                '\nThe previous attempt stalled mid-stream. The partial '
                'output above stands - continue from exactly where it '
                'left off, without repeating already-sent content.';
            if (reasoned) output.add(const ReasoningEnd(complete: false));
            output.add(StreamNotice(
                '${error.error} - stalled; retrying from where the '
                'response left off.'));
            continue pool;
          }
          // Empty completion: a clean stop with no text, reasoning or
          // tool call resends the SAME request on its own per-request
          // budget — the provider may serve a different sample — with no
          // injected instruction (a "continue" nudge risks loops).
          // Consulted after the shared recovery on purpose: an attempt
          // that observed reasoning is reasoning-only and never reaches
          // this block, and finish_reason=length/max_tokens is an output
          // limit, so no attempt spends two budgets and no budget re-arms
          // another. Nothing was published, so nothing is replayed, and
          // every attempt's usage was booked above exactly once.
          // Exhausted (or disabled): the turn FAILS with the wire's
          // diagnostic and the count — never as a blank reply.
          if (error.providerCode == 'empty_completion' &&
              !published &&
              !error.requiresUserAction) {
            final limit = policy.limits.emptyResponseRetries;
            if (limit > 0 && emptyRetries < limit) {
              emptyRetries++;
              // Extend the pool walk; never cancel members not tried yet.
              attempts = math.max(attempts, attempt + 2);
              output.add(StreamNotice(
                  'empty response - attempt ${emptyRetries + 1}/${limit + 1}: '
                  'the model stopped without text, reasoning or a tool '
                  'call; resending the same request.'));
              continue pool;
            }
            output.add(StreamError(
                '${error.error} Empty response on ${emptyRetries + 1} of '
                '${limit + 1} attempts (empty_response_retries=$limit); '
                'the turn fails here instead of ending as a blank reply. '
                'Re-prompt the turn, or restart the run, once the '
                'provider is serving content.',
                providerCode: 'empty_completion',
                transient: true));
            return;
          }
          if (published || error.requiresUserAction || !retryable) {
            output.add(error);
            return;
          }
          if (attempt + 1 < attempts) {
            output.add(StreamNotice(
                'Pool member ${target.id} failed; trying the next member.'));
            continue;
          }
          // Dedicated 5xx loop: once the pool is exhausted, a
          // pre-publication server error (Cloudflare 520, 502, 503, …)
          // retries with backoff on its OWN per-request budget, so a
          // transient gateway failure does not end the turn on the first
          // attempt when there is no other member to fail over to. A
          // healthy member is still tried first (failover above). The
          // gate cooldown still applies on 503. Exhausted (or disabled),
          // the error surfaces below unchanged.
          if ((error.statusCode ?? 0) >= 500) {
            final limit = policy.limits.serverErrorRetries;
            if (limit > 0 && serverErrorRetries < limit) {
              final base =
                  serverErrorBackoffFirst * (1 << serverErrorRetries);
              final capped =
                  base > serverErrorBackoffCap ? serverErrorBackoffCap : base;
              final u = policy.transportJitter?.call() ??
                  _transportRandomInstance.nextDouble();
              final delay = Duration(
                  milliseconds:
                      (capped.inMilliseconds * (0.5 + 0.5 * u)).round());
              if (serverErrorWaited + delay <= serverErrorBackoffWorstCase) {
                serverErrorRetries++;
                serverErrorWaited += delay;
                output.add(StreamNotice('server error (HTTP '
                    '${error.statusCode}) - attempt '
                    '${serverErrorRetries + 1}/${limit + 1}, '
                    'next in ~${delay.inSeconds}s'));
                final waited =
                    await policy.transportWait(delay, cancelled.future);
                if (!waited || !live) return; // cancellation wins
                // The cursor already points just past THIS member. Put it
                // back so exactly this member, not the rotation's next, is
                // retried. A later non-5xx recovery advances it normally.
                nextTarget = targetIndex;
                // Extend the pool walk; never cancel members not tried yet.
              attempts = math.max(attempts, attempt + 2);
                continue pool;
              }
            }
          }
          output.add(error);
          return;
        }
      } catch (error) {
        if (live) output.add(StreamError('provider policy failed: $error'));
      } finally {
        try {
          settleActive?.call();
        } catch (error) {
          if (live)
            output.add(StreamError('usage recording failed: $error',
                requiresUserAction: true));
        }
        release?.call();
        release = null;
        _cancellations.remove(cancel);
        if (live) {
          live = false;
          cancelled.complete();
        }
        unawaited(output.close());
      }
    }

    output = StreamController<StreamEvent>(
        onListen: () {
          if (_closed) {
            output.add(const StreamError('provider is closed'));
            unawaited(output.close());
            return;
          }
          _cancellations.add(cancel);
          unawaited(run());
        },
        onCancel: cancel);
    return output.stream;
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final cancel in _cancellations.toList()) {
      cancel();
    }
    for (final member in _members.values) {
      member.close();
    }
    policy._providers.remove(this);
  }
}

/// FIFO start spacing and concurrency. Cancelled waiters never start work.
final class LaunchGate {
  LaunchGate({this.interval = Duration.zero, this.maxConcurrent = 4});
  Duration interval;
  int maxConcurrent;
  final _waiting = <Completer<void Function()?>>[];
  var _active = 0;
  var _next = DateTime.fromMillisecondsSinceEpoch(0);
  var _lastStart = DateTime.fromMillisecondsSinceEpoch(0);
  var _cooldownUntil = DateTime.fromMillisecondsSinceEpoch(0);
  Timer? _timer;
  bool _closed = false;
  bool get waiting =>
      _waiting.isNotEmpty ||
      DateTime.now().isBefore(_next) ||
      (maxConcurrent > 0 && _active >= maxConcurrent);
  void configure({required Duration interval, required int maxConcurrent}) {
    if (this.interval == interval && this.maxConcurrent == maxConcurrent)
      return;
    this.interval = interval;
    this.maxConcurrent = maxConcurrent;
    _next = _lastStart.add(interval);
    if (_cooldownUntil.isAfter(_next)) _next = _cooldownUntil;
    _timer?.cancel();
    _timer = null;
    _pump();
  }

  Future<void Function()?> acquire(Future<void> cancelled) {
    if (_closed) return Future.value(null);
    final entry = Completer<void Function()?>();
    _waiting.add(entry);
    unawaited(Future.any([cancelled, entry.future]).then((_) {
      if (!entry.isCompleted) {
        _waiting.remove(entry);
        entry.complete(null);
        _pump();
      }
    }));
    _pump();
    return entry.future;
  }

  void cooldown(Duration delay) {
    final until = DateTime.now()
        .add(Duration(milliseconds: math.min(delay.inMilliseconds, 60000)));
    if (until.isAfter(_next)) _next = until;
    if (until.isAfter(_cooldownUntil)) _cooldownUntil = until;
    _timer?.cancel();
    _timer = null;
    _pump();
  }

  void _pump() {
    if (_closed ||
        _waiting.isEmpty ||
        (maxConcurrent > 0 && _active >= maxConcurrent)) return;
    final remaining = _next.difference(DateTime.now());
    if (remaining > Duration.zero) {
      _timer ??= Timer(remaining, () {
        _timer = null;
        _pump();
      });
      return;
    }
    final entry = _waiting.removeAt(0);
    _active++;
    _lastStart = DateTime.now();
    _next = _lastStart.add(interval);
    var released = false;
    entry.complete(() {
      if (released) return;
      released = true;
      _active--;
      _pump();
    });
    _pump();
  }

  void close() {
    _closed = true;
    _timer?.cancel();
    for (final entry in _waiting) {
      entry.complete(null);
    }
    _waiting.clear();
  }
}
