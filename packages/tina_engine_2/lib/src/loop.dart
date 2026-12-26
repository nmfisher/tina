/// The loop. One file. Five steps, top to bottom:
///
/// 1. take the input
/// 2. build the request
/// 3. call the model
/// 4. run the tool calls
/// 5. append the results, and repeat from step 2 until the model asks for
///    no tools
///
/// The loop owns an **append-only log** (`tina_core`'s session entries) and
/// is its only writer. Every turn appends its entries — turn started, the
/// input as typed, one entry per plugin rewrite naming the plugin, one per
/// message, turn ended with the stop reason and the usage the providers
/// reported — and publishes each entry to the listeners (a store, a UI).
/// There is no transcript list beside it: the messages a request carries
/// are **derived per request** from the log via `deriveSession`, with the
/// turn being written included and every abandoned turn left out.
///
/// Plugins own decisions, made by writing to the [TurnContext] they are
/// handed — the loop copies the context before every plugin call, hands
/// the copy over, and keeps the copy the call wrote, so a plugin that
/// throws has its writes dropped and the phase fails closed. A plugin that
/// throws has its entries dropped too: entry appends happen on the loop's
/// side of the phase boundary, after the writes are kept.
///
/// Value types (Message, ToolSchema, ToolUse, ToolResult, stream events)
/// come from `tina_core`; the model boundary is its streaming
/// `LlmProvider.send`.
library;

import 'dart:async'
    show Completer, FutureOr, StreamController, StreamSubscription, unawaited;
import 'dart:collection';

import 'package:tina_core/tina_core.dart';

import 'context.dart';
import 'message_projection.dart';
import 'model.dart';
import 'plugin.dart';
import 'tool_breaker.dart';
import 'tool_execution.dart';

/// Why an entry reached a listener: [LogEvent.appended] as it landed (in
/// order, exactly once per entry), [LogEvent.replay] when a listener
/// subscribes and receives the log that already exists.
enum LogEvent { appended, replay }

TurnStopReason _turnReason(StopReason r) =>
    TurnStopReason.values.byName(r.name);

final class _LogListener {
  _LogListener(this.id, this.onBatch, {required this.batched});
  final int id;
  final void Function(List<SessionEntry> entries, LogEvent event) onBatch;
  final bool batched;
  final pending = Queue<(List<SessionEntry>, LogEvent)>();

  void enqueue(List<SessionEntry> entries, LogEvent event) {
    if (entries.isEmpty) return;
    if (batched) {
      pending.add((entries, event));
    } else {
      for (final entry in entries) {
        pending.add((List<SessionEntry>.unmodifiable([entry]), event));
      }
    }
  }
}

/// A failed enforcement hook: thrown by [_PhaseFailed]'s phase, caught by
/// the phase's call site, which applies the phase's contract — end the
/// turn as an error (onPrompt, onInput, beforeModelCall: the signal
/// reaches `runTurn`'s single exit and becomes `finish(error, ...)`) or
/// close the tool batch with error results (beforeToolCall,
/// afterToolResult: caught locally, the guarded action never runs).
/// Never escapes to the caller.
final class _PhaseFailed {
  _PhaseFailed(this.failure);
  final HookFailure failure;
}

/// The agent loop.
final class AgentLoop {
  AgentLoop({
    required LlmProvider provider,
    required List<AgentPlugin> plugins,
    SessionSettings settings = const SessionSettings(),
    List<SessionEntry> seedLog = const [],
    ClockPort? clock,
  })  : _provider = provider,
        _clock = clock ?? const SystemClock(),
        _settings = settings {
    _log.addAll(seedLog.map((entry) => entry is PluginStateEntry
        ? SessionEntry.fromJson(entry.toJson())
        : entry));
    _seq = _log.length;
    _publishedSeq = _seq - 1;
    for (final p in plugins) {
      addPlugin(p);
    }
  }

  LlmProvider _provider;
  LlmProvider? _pendingProvider;

  /// The session clock. Every log entry timestamp and observation stamp
  /// goes through it, so tests can pin time and a wasm host can supply
  /// its own; the default reads the system clock (dart:core, wasm-safe).
  final ClockPort _clock;

  /// The session clock, for observers that stamp activity metadata.
  ClockPort get clock => _clock;

  String _now() => _clock.now().toUtc().toIso8601String();

  /// The session's provider, read-only. Compaction needs it: the summary
  /// is one extra request on the provider the turn already uses — the
  /// plugin does not build its own and never closes this one.
  LlmProvider get provider => _provider;

  /// Read current tool registration metadata, including after plugin changes.
  ToolSchema? toolSchema(String name) {
    // Match the turn's pinned tool map: the last registration wins.
    for (final plugin in _inOrder().reversed) {
      for (final schema in plugin.tools.reversed) {
        if (schema.name == name) return schema;
      }
    }
    return null;
  }

  /// Replace the request resource for future requests.
  ///
  /// A running turn owns the request stream and refuses the change. Work
  /// between turns — a compaction summary — keeps the provider it started
  /// with: while such work owns the loop the replacement is queued and
  /// installed the moment it ends, so an in-flight request is never
  /// redirected or closed underneath. A superseded queued replacement is
  /// closed unused.
  void replaceProvider(LlmProvider provider) {
    if (_inTurn) throw StateError('provider changes require an idle loop');
    if (_running) {
      _pendingProvider?.close();
      _pendingProvider = provider;
      return;
    }
    _installProvider(provider);
  }

  void _installProvider(LlmProvider provider) {
    final old = _provider;
    _provider = provider;
    old.close();
  }

  /// Apply a replacement queued while between-turns work held the loop.
  /// Runs inside the same synchronous block that clears `_running`, so no
  /// caller can observe an idle loop that still owes a provider.
  void _flushPendingProvider() {
    final pending = _pendingProvider;
    if (pending == null) return;
    _pendingProvider = null;
    _installProvider(pending);
  }

  /// Reserve the session for an asynchronous operation outside a turn.
  Future<T> betweenTurns<T>(Future<T> Function() operation) async {
    if (running) throw StateError('session is busy');
    _running = true;
    try {
      return await operation();
    } finally {
      _running = false;
      _flushPendingProvider();
    }
  }

  void clearHistory() {
    if (running) throw StateError('clear between turns');
    _append(ContextClearedEntry(at: _now()));
  }

  /// Cut the active conversation at entry seq [toSeq]: append a [CutEntry]
  /// derivation directive marking the active position, so every later
  /// derive and replay stops seeing entries in `[toSeq, this directive)`.
  /// Between turns only. Nothing is deleted — the log keeps every entry
  /// (the removed tail stays persisted and exportable). `toSeq` must
  /// address the log (`0 <= toSeq <= _seq`); `toSeq == _seq` is a no-op
  /// directive. Any user-facing surface for this call belongs to a
  /// plugin; the loop only knows directives.
  void cutFrom(int toSeq) {
    if (running) throw StateError('cut between turns');
    if (toSeq < 0 || toSeq > _seq) {
      throw RangeError.range(toSeq, 0, _seq, 'cut position');
    }
    _append(CutEntry(toSeq: toSeq, at: _now()));
  }

  /// Plugins in registration order. A duplicate id throws here.
  final LinkedHashMap<String, AgentPlugin> _byId = LinkedHashMap();

  /// One token per turn; contexts retain their token after the turn ends.
  CancelToken _cancel = CancelToken();
  bool _running = false;

  /// The session log — the loop's only conversation state. Append-only;
  /// `_seq` is the next entry's position, so a store that persists by
  /// position can detect a gap (corruption) and can never delete.
  final List<SessionEntry> _log = [];
  int _seq = 0;
  int _publishedSeq = -1;
  bool _publicationFailed = false;

  /// Observers may only claim the contiguous prefix whose synchronous
  /// subscribers (including persistence) completed. A failed publication
  /// prevents later entries from hiding that gap until the session is reopened.
  int get publishedSeq => _publishedSeq;
  bool get publicationFailed => _publicationFailed;
  bool get publishing => _dispatchDepth != 0;
  List<Input> get pendingInputs => List.unmodifiable(_inputs);

  List<SessionEntry> publishedEntries(
      {required int afterSeq, required int throughSeq, required int limit}) {
    if (afterSeq < -1 ||
        throughSeq < afterSeq ||
        throughSeq > publishedSeq ||
        limit < 1) {
      throw RangeError('Invalid published history bounds');
    }
    return List.unmodifiable(
        _log.skip(afterSeq + 1).take((throughSeq - afterSeq).clamp(0, limit)));
  }

  /// Structural settings for request derivation.
  final SessionSettings _settings;

  final List<_LogListener> _listeners = [];
  int _nextListenerId = 0;
  int _dispatchDepth = 0;
  (Object, StackTrace)? _dispatchFailure;

  /// True between [runTurn]'s start and its single exit; compaction is a
  /// between-turns operation and refuses to run mid-turn.
  bool _inTurn = false;

  /// Whether a foreground turn is constructing or consuming model requests.
  bool get inTurn => _inTurn;
  bool get running => _running;

  /// Run order: ascending [AgentPlugin.order], ties broken by id, so the
  /// sequence is the same every run.
  List<AgentPlugin> _inOrder() {
    final list = _byId.values.toList()
      ..sort((a, b) => a.order != b.order
          ? a.order.compareTo(b.order)
          : a.id.compareTo(b.id));
    return list;
  }

  /// Register a plugin. A duplicate id throws.
  void addPlugin(AgentPlugin plugin) {
    validatePluginId(plugin.id);
    if (_byId.containsKey(plugin.id)) {
      throw ArgumentError('duplicate plugin id: ${plugin.id}');
    }
    _byId[plugin.id] = plugin;
  }

  /// Remove a plugin. Dispatch re-checks liveness.
  void removePlugin(String id) {
    _byId.remove(id);
    if (_resultLimiterOwner == id) {
      _resultLimiter = null;
      _resultLimiterOwner = null;
    }
    if (_batchPreparerOwner == id) {
      _batchPreparer = null;
      _batchPreparerOwner = null;
    }
    for (final name in _executorOwners.keys
        .where((name) => _executorOwners[name] == id)
        .toList()) {
      _executors.remove(name);
      _executorOwners.remove(name);
    }
    for (final handle in _listenerOwners.keys
        .where((handle) => _listenerOwners[handle] == id)
        .toList()) {
      unsubscribe(handle);
    }
  }

  String? _mounting;
  final _executorOwners = <String, String>{};
  final _listenerOwners = <int, String>{};

  /// Track registrations made by the plugin, including partial mounts.
  void mountPlugin(AgentPlugin plugin) {
    if (_mounting != null) throw StateError('nested plugin mount');
    _mounting = plugin.id;
    try {
      plugin.mountOn(this);
    } finally {
      _mounting = null;
    }
  }

  /// Give a tool its executor. Executors are not part of [ToolSchema]: they
  /// run in-process and return the full [ToolResult] — content plus flags —
  /// and `afterToolResult` can replace what they returned. An existing
  /// string-returning function wraps with [stringExecutor].
  void registerExecutor(String tool,
          Future<ToolResult> Function(Map<String, Object?>) exec) =>
      registerContextExecutor(tool, (input, _) => exec(input));

  void registerContextExecutor(String tool, ContextToolExecutor exec) {
    final owner = _mounting;
    if (owner != null &&
        _executors.containsKey(tool) &&
        _executorOwners[tool] != owner) {
      throw StateError('executor "$tool" is already registered');
    }
    _executors[tool] = exec;
    if (owner != null) _executorOwners[tool] = owner;
  }

  // The tool owner can provide a bounded transcript projection and a
  // read-only batch preparation callback. Actual guard/result hooks retain
  // their established per-call ordering, including denial and cancellation.
  ToolResult Function(ToolUse, ToolResult)? _resultLimiter;
  String? _resultLimiterOwner;
  Future<void> Function(List<ToolUse>, bool Function())? _batchPreparer;
  String? _batchPreparerOwner;

  void registerToolResultLimiter(
      String owner, ToolResult Function(ToolUse, ToolResult) limiter) {
    if (!_byId.containsKey(owner) ||
        (_mounting != null && _mounting != owner) ||
        (_resultLimiterOwner != null && _resultLimiterOwner != owner)) {
      throw StateError('Invalid tool result limiter owner');
    }
    _resultLimiterOwner = owner;
    _resultLimiter = limiter;
  }

  void registerReadBatchPreparer(String owner,
      Future<void> Function(List<ToolUse>, bool Function()) prepare) {
    if (!_byId.containsKey(owner) ||
        (_mounting != null && _mounting != owner) ||
        (_batchPreparerOwner != null && _batchPreparerOwner != owner)) {
      throw StateError('Invalid read batch preparer owner');
    }
    _batchPreparerOwner = owner;
    _batchPreparer = prepare;
  }

  final Map<String, ContextToolExecutor> _executors = {};

  final _toolActivity = StreamController<ToolActivity>.broadcast(sync: true);

  /// Live execution observations. Results in the log remain authoritative.
  Stream<ToolActivity> get toolActivity => _toolActivity.stream;

  /// The one cancellation path.
  ///
  /// Setting the token is only half of "stop": a turn parked inside the
  /// provider's stream (a slow model, a stalled network) would sit there
  /// until the socket gave up. So [cancel] also closes the stream the
  /// loop is currently awaiting — if one is in flight. Closing from
  /// outside ends an `await for` immediately; the loop's await throws,
  /// the existing catch treats it like any provider error, and the turn
  /// exits through the one [finish] with the cancel already recorded.
  /// No-op when no call is in flight: the flag alone stops the turn at
  /// the next check.
  void cancel(String why) {
    _cancel.cancel(why);
    _dropInputs(StopReason.cancelled, why);
    _modelCall?.close();
  }

  final _inputSettlements = StreamController<InputSettlement>.broadcast();

  /// One settlement per consumed or dropped input, after turn publication and
  /// post-turn hooks have settled. Errors still propagate from [runTurn].
  Stream<InputSettlement> get inputSettlements => _inputSettlements.stream;

  void _dropInputs(StopReason reason, String detail) {
    final dropped = _inputs.toList();
    _inputs.clear();
    for (final input in dropped) {
      _inputSettlements
          .add(InputSettlement(input.id, reason, detail, started: false));
    }
  }

  /// Cancellation of the current turn. Capture on TurnStartedEntry; a later
  /// turn receives a fresh signal. Observers cannot cancel through this future.
  Future<void> get whenCancelled => _cancel.whenCancelled;

  final _inputs = Queue<Input>();

  /// Inputs accepted during a turn, awaiting their own transcript turn.
  int get pendingInputCount => _inputs.length;

  /// Whether a running turn can accept steering input right now. False during
  /// post-turn work, between-turn operations, and cancellation cleanup.
  bool get acceptsInput => _running && _inTurn && !_cancel.cancelled;
  Completer<void> _inputPending = Completer<void>();

  /// Accept input while work is running. Only the loop writes it to the log,
  /// after pending tool calls are paired and before the next request.
  bool offerInput(Input input) {
    if (!acceptsInput || input.text.trim().isEmpty) return false;
    _inputs.add(input);
    if (!_inputPending.isCompleted) _inputPending.complete();
    final call = _modelCall;
    if (call != null && !call.isClosed) unawaited(call.close());
    return true;
  }

  /// The model call in flight, when one is — [cancel] closes it so the
  /// turn does not wait on a provider that will not stop on its own.
  StreamController<StreamEvent>? _modelCall;

  /// The log so far — the loop's truth, read-only. `entry` at position
  /// `i` has `seq == i`; a store keyed by position can detect a gap.
  List<SessionEntry> get log => List.unmodifiable(_log);

  /// The next entry's position. Equals `log.length` between turns.
  int get seq => _seq;

  /// The session's settings (system prompt) as the loop holds them.
  SessionSettings get settings => _settings;

  /// Listen to the log. The listener first receives every entry already
  /// in the log as [LogEvent.replay], in order, then each new entry as it
  /// lands as [LogEvent.appended] — which is the hook a persistence store
  /// appends from and a UI renders from. Returns a handle for
  /// [unsubscribe]. Entry payloads are immutable; listeners may keep them.
  int subscribe(void Function(SessionEntry entry, LogEvent event) onEntry) =>
      _subscribe((entries, event) => onEntry(entries.single, event),
          batched: false);

  /// Synchronous batch delivery. The whole batch is visible in [log] before
  /// notification, with contiguous sequence numbers. Batch listeners run
  /// before per-entry observers, so their writes finish before observers act.
  /// Existing history is replayed as one batch; replay makes no new entries.
  /// A callback must finish its work before returning, and must throw on failure.
  int subscribeBatches(
          void Function(List<SessionEntry> entries, LogEvent event) onBatch) =>
      _subscribe(onBatch, batched: true);

  int _subscribe(
      void Function(List<SessionEntry> entries, LogEvent event) onBatch,
      {required bool batched}) {
    final id = _nextListenerId++;
    if (_mounting != null) _listenerOwners[id] = _mounting!;
    final listener = _LogListener(id, onBatch, batched: batched);
    _listeners.add(listener);
    listener.enqueue(log, LogEvent.replay);
    try {
      _dispatch(() => _flush(listener));
    } catch (_) {
      unsubscribe(id);
      rethrow;
    }
    return id;
  }

  void unsubscribe(int handle) {
    for (final listener in _listeners.where((l) => l.id == handle)) {
      listener.pending.clear();
    }
    _listeners.removeWhere((l) => l.id == handle);
    _listenerOwners.remove(handle);
  }

  /// Append to the log and publish to the listeners. The only write path;
  /// `_seq` is the entry's position. Listener failures propagate; entries
  /// already added in memory are not a claim that persistence succeeded.
  SessionEntry _append(SessionEntry entry) => _appendBatch([entry]).single;

  List<SessionEntry> _appendBatch(List<SessionEntry> entries) {
    final stored = List<SessionEntry>.unmodifiable([
      for (final entry in entries) entry.withSeq(_seq++),
    ]);
    _log.addAll(stored);
    final listeners = [
      ..._listeners.where((l) => l.batched),
      ..._listeners.where((l) => !l.batched),
    ];
    for (final listener in listeners) {
      listener.enqueue(stored, LogEvent.appended);
    }
    _dispatch(() {
      for (final listener in listeners) {
        _flush(listener);
      }
    });
    return stored;
  }

  void _checkDispatchFailure() {
    if (_dispatchFailure case final failure?) {
      Error.throwWithStackTrace(failure.$1, failure.$2);
    }
  }

  void _flush(_LogListener listener) {
    // Remove before calling: a re-entrant append drains the remaining older
    // entries first, including the tail of a per-entry adapter's batch.
    while (listener.pending.isNotEmpty) {
      _checkDispatchFailure();
      final (entries, event) = listener.pending.removeFirst();
      listener.onBatch(entries, event);
    }
  }

  void _dispatch(void Function() notify) {
    _dispatchDepth++;
    try {
      if (_dispatchFailure == null) notify();
      // A listener cannot hide a nested append failure by catching it.
      _checkDispatchFailure();
    } catch (error, stack) {
      _dispatchFailure ??= (error, stack);
      rethrow;
    } finally {
      if (--_dispatchDepth == 0) {
        if (_dispatchFailure != null && _seq - 1 > _publishedSeq) {
          _publicationFailed = true;
        }
        if (_dispatchFailure == null && !_publicationFailed) {
          _publishedSeq = _seq - 1;
        }
        for (final listener in _listeners) {
          listener.pending.clear();
        }
        _dispatchFailure = null;
      }
    }
  }

  /// The request-shaped view of the log, derived fresh on every call.
  /// Mid-turn this includes the turn being written — the last open turn —
  /// because its messages are what the next request must carry; a
  /// resumed log's older abandoned turns stay out in both cases.
  ///
  /// There is no other copy of the conversation: this list, built from
  /// the log, is what a request is built from.
  DerivedSession derive() =>
      deriveSession(_log, _settings, includePendingTurn: _inTurn);

  /// Compact completed history: replace derived-message positions
  /// [from]..[to] (inclusive, as [derive] counts them today) with one
  /// synthetic user message carrying [summary]. Between turns, or at a
  /// model-call boundary (the `beforeModelCall` phase): the entry's
  /// range must address the list exactly as it stands when it is
  /// appended, and those are the moments where the list is settled —
  /// every tool pair closed, the next request not yet built. Anywhere
  /// else mid-turn the list is about to grow, and the call is refused.
  /// The dropped text
  /// is gone from the derived view but the log stays append-only: the
  /// [CompactedEntry] records what was replaced.
  ///
  /// First, any registered [MessageProjection] is offered the splice, in
  /// registration order, stopping at the first that serves it: a
  /// projection that owns the view the next request is built from rewrites
  /// itself and records its own snapshot instead. With no projection
  /// accepting (the default: none registered, or all decline) the
  /// [CompactedEntry] below is appended exactly as before. The range is
  /// validated against the core derive either way, so both branches start
  /// from the same precondition; a projection that throws propagates the
  /// error with nothing appended — one compaction, never two divergent
  /// histories.
  /// True only during the `beforeModelCall` phase: the one mid-turn
  /// moment where the derived view is settled enough to compact.
  bool _atModelCallBoundary = false;

  /// Returns whether a [MessageProjection] served the splice: true when
  /// one did (its own view changed, nothing appended by the loop), false
  /// when the [CompactedEntry] was. A caller that rebuilds a request
  /// from [derive] after a compaction must not do so when a projection
  /// served it — the core derive does not carry the projection's view.
  bool compact(int from, int to, String summary) {
    if (_inTurn && !_atModelCallBoundary) {
      throw StateError(
          'compact between turns or at a model-call boundary, not mid-turn');
    }
    final view = derive();
    if (from < 0 || to < from || to >= view.messages.length) {
      throw RangeError.range(
          to, from, view.messages.length - 1, 'compaction range');
    }
    for (final plugin in _byId.values) {
      if (plugin case MessageProjection projection
          when projection
              .applyCompaction((from: from, to: to, summary: summary))) {
        return true;
      }
    }
    _append(CompactedEntry(
        replacedFrom: from, replacedTo: to, summary: summary, at: _now()));
    return false;
  }

  /// Record one piece of plugin orchestration state in the log — the
  /// session's plan today, and any later whole-state blob of the same
  /// shape. The entry **is** the state: the latest one wins in a derive,
  /// so a resume replays it exactly as the running session saw it. Like
  /// [compact], this writes an entry the plugin cannot reach otherwise
  /// (the log's writer is the loop alone) and accepts one mid-turn —
  /// the tool executor that produced the state runs inside a turn, and
  /// a state change is not a message splice: nothing about the request
  /// under construction shifts under it.
  void _recordState(PluginStateEntry entry) =>
      _append(PluginStateEntry.snapshot(
          pluginId: entry.pluginId,
          stateKey: entry.stateKey,
          schemaVersion: entry.schemaVersion,
          value: entry.value,
          at: entry.at));

  /// A writer bound to a registered owner. Capturing it cannot forge structural
  /// entries or write another namespace, and removing the owner invalidates it.
  void Function(PluginStateEntry) stateWriter(String pluginId) {
    final owner = _byId[pluginId];
    if (owner == null || (_mounting != null && _mounting != pluginId))
      throw StateError('State writer owner is not mounted');
    return (entry) {
      if (!identical(_byId[pluginId], owner) || entry.pluginId != pluginId)
        throw StateError('Invalid state writer owner');
      _recordState(entry);
    };
  }

  void recordUsage(UsageRecordedEntry entry) => _append(entry);

  /// The end entry appended on a crash path: listener errors on this one
  /// write are suppressed (the original error is what must surface; a
  /// second throw here would hide it), but the write itself happens.
  void _appendCrashEnd(String turnId, EntryUsage usage) {
    // Entries enter memory before notification. A failed end listener
    // must not cause a second end entry for the same turn.
    for (final entry in _log.reversed) {
      if (entry is TurnEndedEntry && entry.turnId == turnId) return;
      if (entry is TurnStartedEntry && entry.turnId == turnId) break;
    }
    final entry = TurnEndedEntry(
        turnId: turnId,
        reason: TurnStopReason.error,
        usage: usage,
        at: _now(),
        detail: 'the loop failed before the turn could end');
    try {
      _append(entry);
    } catch (_) {
      // the original error outranks this one
    }
  }

  /// The fresh context a turn starts from: the input as it arrived, the
  /// derived view so far, no sections yet, the pinned tools.
  TurnContext _start(Input raw, List<ToolSchema> pinned) => TurnContext(
        _cancel,
        input: raw,
        messages: List.of(derive().messages),
        promptSections: const [],
        pinnedTools: List.of(pinned),
        modelName: _provider.model,
      );

  /// One plugin phase. The copy rule lives here, in one place: each plugin
  /// is handed a copy of the *current* state, the copy it wrote is kept.
  ///
  /// Hooks are awaited in order, so an async hook finishes before the next
  /// plugin runs. A pending hook races the turn's cancellation: on
  /// cancellation the hook is abandoned — its writes are not accepted, its
  /// late errors are observed and discarded — and the phase stops; the
  /// loop's next cancellation check ends the turn.
  ///
  /// Fail-closed: a hook that throws records the [HookFailure] and throws
  /// [_PhaseFailed] at the phase's call site, which applies the phase's
  /// contract — end the turn as an error (onPrompt, onInput,
  /// beforeModelCall: nobody catches it below `runTurn`'s exit) or close
  /// the tool batch with error results (beforeToolCall, afterToolResult:
  /// caught locally, the guarded action never runs).
  ///
  /// `observational: true` marks the completion phase (`onTurnEnd`): the
  /// outcome is already committed, so a failure is recorded, the written
  /// copy is kept, and the remaining plugins still run.
  ///
  /// [keep], when given, runs after a copy is accepted — the input phase
  /// appends its rewrite entries there, on the loop's side of the boundary.
  /// [stopWhen], when given, ends the phase after an accepted copy that
  /// satisfies it (the guard phase stops at the first non-allow decision:
  /// later guards neither run nor overwrite).
  Future<TurnContext> _phase(
    TurnContext ctx,
    String phaseName,
    FutureOr<void> Function(AgentPlugin p, TurnContext c) body, {
    bool observational = false,
    void Function(AgentPlugin p, TurnContext c)? keep,
    bool Function(TurnContext c)? stopWhen,
    Map<String, int>? timings,
  }) async {
    for (final p in _inOrder()) {
      if (!observational && _cancel.cancelled) break;
      final copy = ctx.copy();
      Object? thrown;
      final hookWatch = timings == null ? null : (Stopwatch()..start());
      final hookFuture = Future<void>.sync(
          () => withProviderPurpose('${p.id}/$phaseName', () => body(p, copy)));
      // Observe late errors: if cancellation wins the race below, the
      // hook's eventual failure must not surface as an unhandled zone
      // error. Racing still delivers the error synchronously thrown or
      // completed before cancellation.
      hookFuture.ignore();
      try {
        if (observational) {
          await hookFuture;
        } else {
          await Future.any<void>([hookFuture, copy.whenCancelled]);
        }
      } catch (e) {
        thrown = e;
      } finally {
        if (hookWatch != null && hookWatch.elapsedMilliseconds > 0) {
          timings!['guard/${p.id}'] = hookWatch.elapsedMilliseconds;
        }
      }
      if (thrown != null) {
        final failure = HookFailure(
            pluginId: p.id,
            phase: phaseName,
            reason: HookFailureReason.threw,
            message: _safeMessage(thrown),
            error: thrown);
        _hookFailures.add(failure);
        if (!observational) throw _PhaseFailed(failure);
        ctx = copy; // onTurnEnd: the outcome is committed either way
        continue;
      }
      if (!observational && copy.stopRequest != null) {
        final stop = copy.stopRequest!;
        _stopRequest ??= StopRequest(
            pluginId: p.id,
            code: stop.code,
            detail: stop.detail,
            failure: stop.failure);
      }
      if (!observational && _cancel.cancelled) {
        // The hook was abandoned mid-await, not completed: its writes are
        // not accepted and its late errors are discarded.
        break;
      }
      ctx = copy;
      keep?.call(p, copy);
      if (stopWhen != null && stopWhen(copy)) break;
    }
    return ctx;
  }

  /// The accepted plugin stop request for the running turn, if any. Set
  /// through a kept copy's [TurnContext.requestStop]; read at the loop's
  /// stop checks and recorded in the turn's end entry. Cleared with the
  /// cancel token when the turn exits.
  StopRequest? _stopRequest;

  /// Every phase failure this loop has recorded, oldest first. The
  /// structured diagnostic channel: plugin id, phase, a safe message, and
  /// the original error for an explicit sink. Nothing here is placed in a
  /// prompt or a tool result by the loop.
  final List<HookFailure> _hookFailures = [];
  List<HookFailure> get hookFailures => List.unmodifiable(_hookFailures);

  /// A safe one-line summary of a thrown error: the runtime type — plus
  /// the text only when the thrown object *is* a short string. Anything
  /// richer (an exception's message can carry paths, arguments, payload
  /// fragments) stays out of prompts, tool results and outcome details by
  /// default; an explicit diagnostic sink reads [HookFailure.error].
  static String _safeMessage(Object error) {
    if (error is String) return error.length <= 200 ? error : 'String (long)';
    return error.runtimeType.toString();
  }

  /// The system prompt: the context's sections joined by a blank line, in
  /// the order they were added. A plugin adds one section, never a whole
  /// prompt; an empty section contributes nothing. With no sections the
  /// prompt is an empty string — the core owns no prompt text.
  static String _joinSections(List<String> sections) => [
        for (final s in sections)
          if (s.isNotEmpty) s,
      ].join('\n\n');

  /// Run the input and any inputs accepted while it runs. [withTurnScope]
  /// wraps each individual turn, including queued inputs, so an owner can
  /// give asynchronous work a lifetime that never leaks into its successor.
  Future<Outcome> runTurn(Input raw,
      {void Function(Outcome)? onOutcome,
      Future<Outcome> Function(Future<Outcome> Function())?
          withTurnScope}) async {
    if (_running) throw StateError('a turn is already running');
    _running = true;
    Future<Outcome> run(Input input) async {
      try {
        final outcome = await (withTurnScope == null
            ? _runTurn(input)
            : withTurnScope(() => _runTurn(input)));
        onOutcome?.call(outcome);
        _inputSettlements.add(InputSettlement(
            input.id, outcome.stopReason, outcome.detail,
            providerCode: outcome.providerCode,
            started: true));
        return outcome;
      } catch (error) {
        _inputSettlements.add(InputSettlement(
            input.id, StopReason.error, 'Input failed (${error.runtimeType})',
            started: true));
        rethrow;
      } finally {
        // A replacement queued during this input's post-turn work —
        // automatic compaction — belongs to the next request, not to a
        // later queued input.
        _flushPendingProvider();
      }
    }

    var dropReason = StopReason.cancelled;
    var dropDetail = 'Input queue closed';
    try {
      var outcome = await run(raw);
      while (_inputs.isNotEmpty) {
        final next = _inputs.removeFirst();
        _inputPending = Completer<void>();
        if (_inputs.isNotEmpty) _inputPending.complete();
        _cancel = CancelToken();
        outcome = await run(next);
      }
      return outcome;
    } catch (_) {
      dropReason = StopReason.error;
      dropDetail = 'Input dropped after execution failed';
      rethrow;
    } finally {
      _running = false;
      _inTurn = false;
      _cancel = CancelToken();
      _dropInputs(dropReason, dropDetail);
      _inputPending = Completer<void>();
      _flushPendingProvider();
    }
  }

  Future<Outcome> _runTurn(Input raw) async {
    _inTurn = true;
    _stopRequest = null;
    // ------------------------------------------------------------------
    // Step 1: take the input. The pinned tool set is snapshotted once,
    // from the plugins' `tools` getters after preparation, before prompt,
    // input or execution hooks run.
    // ------------------------------------------------------------------
    final pinnedMap = <String, ToolSchema>{};
    final ownerOf = <String, String>{};
    final turnId = raw.id;
    final appended = <Message>[];
    final requests = <Request>[];
    final responses = <Message>[];
    var usage = const EntryUsage();
    String? changedBy;

    /// The turn's tool-call breaker: one per turn, so a new turn resets
    /// every counter. `breakerStop` holds the hard-stop notice once the
    /// model has retried a blocked call once too often.
    final breaker = ToolCallBreaker();
    String? breakerStop;

    // The turn begins in the log before anything else: the start and the
    // raw input as typed are the two entries no path may skip. Listener
    // errors propagate (a broken store must not be papered over), but the
    // try below still lands the turn's end entry when they do.
    try {
      _appendBatch([
        TurnStartedEntry(turnId: turnId, at: _now(), model: _provider.model),
        InputRecordedEntry(
            turnId: turnId, text: raw.text, human: raw.human, at: _now()),
      ]);
    } catch (e) {
      _inTurn = false;
      _appendCrashEnd(turnId, usage);
      rethrow;
    }

    var ctx = _start(raw, const []);

    // The single exit: record the turn's end in the log, build the
    // outcome, fan out onTurnEnd, return. Every exit — complete,
    // cancelled, provider error, even a loop-internal throw — comes
    // through here, so a started turn always ends in the log.
    Future<Outcome> finish(StopReason reason, String detail,
        {MessageAppendedEntry? finalReply, String? providerCode}) async {
      final stop = _stopRequest;
      if (stop != null && reason == StopReason.cancelled) {
        detail = stop.detail;
        // A stop its plugin marked as the turn's failure — a policy's
        // ceiling — is recorded as an error, not a cancellation: the
        // status view, the event stream and the goal loop all read a
        // failed turn from the reason, and a cancelled one as the
        // operator's doing.
        if (stop.failure) reason = StopReason.error;
      }
      // A turn that did not complete records WHY in the log itself — the
      // loud-failure diagnostic a provider error carries, a cancellation's
      // reason — so a resume, a status view or an event consumer reads it
      // from the log alone. A complete turn's reply is its message; it is
      // not repeated here.
      final recorded = reason == StopReason.complete || detail.isEmpty
          ? null
          : (detail.length > turnDetailLimit
              ? '${detail.substring(0, turnDetailLimit - 1)}…'
              : detail);
      _appendBatch([
        if (finalReply != null) finalReply,
        TurnEndedEntry(
            turnId: turnId,
            reason: _turnReason(reason),
            usage: usage,
            at: _now(),
            stop: stop?.toJson(),
            providerCode: providerCode,
            detail: recorded),
      ]);
      final outcome = Outcome(
          stopReason: reason,
          messages: List.of(appended),
          modelRequests: [for (final r in requests) r.snapshot()],
          modelResponses: List.of(responses),
          usage: responses.length,
          detail: detail,
          changedBy: changedBy,
          stopRequest: stop,
          providerCode: providerCode);
      _inTurn = false; // The transcript turn is closed before post-turn work.
      await _phase(ctx, 'onTurnEnd', (p, c) {
        c.outcome = outcome;
        return p.onTurnEnd(c);
      }, observational: true);
      return outcome;
    }

    try {
      ctx = await _phase(ctx, 'prepareTurn', (p, c) => p.prepareTurn(c));
      if (_cancel.cancelled) {
        return await finish(StopReason.cancelled, _cancel.reason);
      }
      for (final plugin in _inOrder()) {
        for (final tool in plugin.tools) {
          pinnedMap[tool.name] = tool;
          ownerOf[tool.name] = plugin.id;
        }
      }
      ctx.pinnedTools = List.of(pinnedMap.values);
      // Prompt-section phase, once per turn. The sections the plugins add
      // here are the base; `beforeModelCall` may adjust them per call.
      // A throwing onPrompt is fail-closed: the turn ends as an error
      // before any model request, so required instructions are never
      // silently missing from a sent request.
      ctx = await _phase(ctx, 'onPrompt', (p, c) => p.onPrompt(c));
      if (_cancel.cancelled)
        return await finish(StopReason.cancelled, _cancel.reason);
      final baseSections = List.of(ctx.promptSections);
      final baseSessionContext = Map.of(ctx.sessionContext);

      // Input phase. A rewrite is an assignment to `c.input`; the last
      // rewrite is the one the turn takes — and each one lands in the log
      // naming the plugin, because a rewrite cannot be recomputed later.
      // A throwing input guard is fail-closed: the turn stops before the
      // user message is recorded and before the provider is called; the
      // raw `input_recorded` entry stays in the log.
      // The comparison is against the input as the PREVIOUS kept plugin
      // left it, not against the phase's start: with the latter, every
      // plugin after one that rewrote the input also read as a rewrite
      // (its copy carried the new text) and was logged as the author.
      var beforeInput = ctx.input;
      ctx = await _phase(
        ctx,
        'onInput',
        (p, c) => p.onInput(c),
        keep: (p, c) {
          if (c.input.text != beforeInput.text ||
              c.input.id != beforeInput.id) {
            changedBy = p.id;
            _append(InputRewrittenEntry(
                turnId: turnId,
                pluginId: p.id,
                text: c.input.text,
                at: _now()));
          }
          beforeInput = c.input;
        },
      );
      if (_cancel.cancelled)
        return await finish(StopReason.cancelled, _cancel.reason);
      final user =
          Message(role: Role.user, content: [TextBlock(ctx.input.text)]);
      _append(MessageAppendedEntry(turnId: turnId, message: user, at: _now()));
      appended.add(user);

      // ------------------------------------------------------------------
      // Steps 2–5. Repeat until the model asks for no tools, the turn is
      // cancelled, or a plugin requests termination.
      // ------------------------------------------------------------------
      while (true) {
        if (_inputs.isNotEmpty) {
          return await finish(
              StopReason.cancelled, 'continuing with new input');
        }
        if (_cancel.cancelled) {
          return await finish(
              StopReason.cancelled, 'cancelled: ${_cancel.reason}');
        }

        // Step 2: build the request. The conversation is derived from the
        // log — there is no second list — then the context is refreshed
        // with it and the per-call phase runs, and the request is built
        // from what the context holds afterwards. A plugin that prunes or
        // redacts prunes this request, never the log.
        final derived = derive();
        ctx
          ..messages = List.of(derived.messages)
          ..promptSections = List.of(baseSections)
          ..sessionContext = Map.of(baseSessionContext)
          ..requestTail = []
          ..call = null
          ..toolResult = null
          ..decision = const Decision.allow();
        // A throwing request hook is fail-closed: this request is never
        // sent and the turn ends as an error before the provider call.
        // The phase is also the one point mid-turn where the transcript
        // is as settled as between turns — every tool pair closed, the
        // request not yet built — so compaction may run here: a request
        // that would not fit the model's window is shrunk before it is
        // sent (see [compact]).
        _atModelCallBoundary = true;
        try {
          ctx = await _phase(
              ctx, 'beforeModelCall', (p, c) => p.beforeModelCall(c));
        } finally {
          _atModelCallBoundary = false;
        }
        if (_inputs.isNotEmpty)
          return await finish(
              StopReason.cancelled, 'continuing with new input');
        if (_cancel.cancelled)
          return await finish(StopReason.cancelled, _cancel.reason);
        final contextUpdates = ctx.pendingSessionContext();
        if (contextUpdates.isNotEmpty) {
          _appendBatch([
            for (final message in contextUpdates)
              MessageAppendedEntry(
                  turnId: turnId, message: message, at: _now()),
          ]);
          appended.addAll(contextUpdates);
        }
        var request = Request(
            systemPrompt: _joinSections(ctx.promptSections),
            messages: [...ctx.messages, ...contextUpdates, ...ctx.requestTail],
            tools: List.of(ctx.pinnedTools));

        // Step 3: call the model. The provider streams: [ToolCallStart]
        // announces each call the model asks for, the text deltas accumulate
        // the answer, and [MessageComplete] carries the final blocks — the
        // tool-use inputs come from there, keyed by the started ids — plus
        // the usage this request booked, summed into the turn's.
        // A [StreamError] ends the turn as StopReason.error, recorded. A
        // provider that throws — at `send` or anywhere in the stream — is
        // caught here: the turn ends the same way, and whatever deltas had
        // already accumulated are kept as the reply, not discarded.
        final starts = <ToolCallStart>[];
        final blocksById = <String, ToolUseBlock>{};
        final deltaText = StringBuffer();
        final reasoning = <ReasoningBlock>[];
        final thinking = StringBuffer();
        void closeThinking({required bool complete, String? signature}) {
          if (thinking.isEmpty) return;
          reasoning.add(ReasoningBlock(thinking.toString(),
              complete: complete, signature: signature));
          thinking.clear();
        }

        MessageComplete? completion;
        StreamError? failure;
        Object? thrown;
        // The loop owns the receiving controller so cancellation ends the
        // turn promptly, even if provider cleanup itself is slow.
        final call = StreamController<StreamEvent>();
        StreamSubscription<StreamEvent>? source;
        _modelCall = call;
        if (_cancel.cancelled) {
          unawaited(call.close());
        } else {
          try {
            source = _provider
                .send(
              system: request.systemPrompt,
              messages: request.messages,
              tools: request.tools,
            )
                .listen(
              (event) {
                if (!call.isClosed) call.add(event);
              },
              onError: (Object error, StackTrace trace) {
                if (!call.isClosed) call.addError(error, trace);
                unawaited(call.close());
              },
              onDone: () {
                unawaited(call.close());
              },
            );
          } catch (error, trace) {
            call.addError(error, trace);
            unawaited(call.close());
          }
        }
        try {
          await for (final event in call.stream) {
            if (event is ToolCallStart) {
              starts.add(event);
            } else if (event is TextDelta) {
              deltaText.write(event.text);
            } else if (event is ReasoningDelta) {
              if (event.startsBlock) closeThinking(complete: false);
              thinking.write(event.text);
            } else if (event is ReasoningEnd) {
              closeThinking(
                  complete: event.complete, signature: event.signature);
            } else if (event is MessageComplete) {
              completion = event;
              final u = event.usage;
              if (u != null) usage += EntryUsage.fromTokens(u);
              for (final b in event.content.whereType<ToolUseBlock>()) {
                blocksById[b.id] = b;
              }
            } else if (event is StreamError) {
              failure = event;
              break;
            }
            // Stream notices are transient; reasoning is retained as metadata.
          }
        } catch (e) {
          thrown = e; // the turn ends below, at the single StreamError exit
        } finally {
          // Cancel delivery now; do not block a turn on a stuck transport's
          // asynchronous cleanup. Late source errors have no consumer.
          unawaited(source?.cancel().catchError((Object _) {}));
        }
        // The call is over — the next step's call, if any, gets its own
        // controller; a [cancel] between calls stops by flag alone.
        _modelCall = null;
        void recordPartialText() {
          closeThinking(complete: false);
          if (deltaText.isEmpty && reasoning.isEmpty) return;
          // Only completed text deltas are retained, never unfinished tool
          // calls. What was shown before interruption survives session resume.
          final partial = Message(
              role: Role.assistant,
              content: [
                if (deltaText.isNotEmpty) TextBlock(deltaText.toString())
              ],
              reasoning: reasoning);
          requests.add(request.snapshot());
          _append(MessageAppendedEntry(
              turnId: turnId, message: partial, at: _now()));
          appended.add(partial);
          responses.add(partial);
        }

        // A cancel that closed the stream mid-call (or raced the setup)
        // ends the turn here: the cancel is the truth, taking precedence
        // over whatever the stream had delivered — never misread as a
        // provider error or as a complete short reply.
        if (_cancel.cancelled) {
          recordPartialText();
          return await finish(
              StopReason.cancelled, 'cancelled: ${_cancel.reason}');
        }
        if (_inputs.isNotEmpty) {
          if (completion == null) {
            recordPartialText();
            return await finish(
                StopReason.cancelled, 'continuing with new input');
          }
          // A completed response's tool calls still need paired results below.
        }
        if (failure != null) {
          recordPartialText();
          return await finish(
              StopReason.error, 'provider error: ${failure.error}',
              providerCode: failure.providerCode);
        }
        if (thrown != null) {
          recordPartialText();
          return await finish(StopReason.error, 'provider error: $thrown');
        }
        // A call announced by [ToolCallStart] whose block never arrived via
        // [MessageComplete] has no [ToolUseBlock] in the log: there
        // is no tool_use to pair a result with, and nothing legitimate to
        // dispatch. Dispatching it would fabricate an empty-input call and a
        // successful result for a tool_use that does not exist, and the
        // assistant reply would be an empty message. So — no dispatch, no
        // result, no reply message; the turn ends with the reason recorded.
        // The pairing invariant is untouched: this case creates neither
        // side of the pair.
        final orphans = [
          for (final s in starts)
            if (!blocksById.containsKey(s.id)) s
        ];
        if (orphans.isNotEmpty) {
          return await finish(
              StopReason.error,
              'provider stream ended before tool call '
              '${[for (final s in orphans) s.id].join(', ')} completed');
        }
        final blocks = completion?.content ??
            [if (deltaText.isNotEmpty) TextBlock(deltaText.toString())];
        final toolCalls = [
          for (final s in starts)
            ToolUse(id: s.id, name: s.name, input: blocksById[s.id]!.input),
        ];
        final replyText =
            [for (final b in blocks.whereType<TextBlock>()) b.text].join();
        requests.add(request.snapshot());
        closeThinking(complete: completion != null);
        final reply = Message(
            role: Role.assistant, content: blocks, reasoning: reasoning);
        final replyEntry =
            MessageAppendedEntry(turnId: turnId, message: reply, at: _now());
        appended.add(reply);
        responses.add(reply);
        if (toolCalls.isEmpty) {
          if (_inputs.isNotEmpty)
            return await finish(
                StopReason.cancelled, 'continuing with new input',
                finalReply: replyEntry);
          return await finish(StopReason.complete, replyText,
              finalReply: replyEntry);
        }
        _append(replyEntry);

        // Step 4: run the tool calls. Liveness first: a plugin that left
        // mid-turn has its call skipped, not crashed on. Then the guard
        // phase, in order — the first non-allow decision stops the phase
        // and the call is not dispatched. A throwing guard is fail-closed:
        // that call never executes, an error result is recorded for it,
        // and the remaining calls in this response are not dispatched.
        // Then the executor; then the result phase, in order, which may
        // replace the result the core records. Attribution (who denied,
        // why) travels in the result's content: the model reads exactly
        // this string.
        var dispatchStopped = false;
        if (_inputs.isEmpty && !_cancel.cancelled) {
          final prepare = _batchPreparer;
          if (prepare != null) {
            try {
              await prepare(List.unmodifiable(toolCalls),
                  () => _cancel.cancelled || _inputs.isNotEmpty);
            } catch (_) {
              // Preparation is an optimization. Each ordinary executor and
              // its guards still run if the preparation cannot serve it.
            }
          }
        }
        for (final call in toolCalls) {
          ToolResult result;
          int? guardMs, executionMs, resultHookMs;
          final guardTimings = <String, int>{};
          var limited = false;
          if (_inputs.isNotEmpty) {
            result = ToolResult('not executed: new user input received',
                isError: true);
          } else if (dispatchStopped) {
            result = ToolResult(
                'not dispatched: an earlier call in this response stopped '
                'dispatch',
                isError: true);
          } else if (_cancel.cancelled) {
            result = ToolResult('cancelled: ${_cancel.reason}', isError: true);
          } else {
            final owner = ownerOf[call.name];
            if (owner != null && !_byId.containsKey(owner)) {
              result = ToolResult('skipped: plugin $owner left', isError: true);
            } else if (breaker.blocks(call.name, call.input)) {
              // Circuit breaker: this exact call already failed the same
              // way twice. It is refused without executing — and without
              // the guard phase, because a call that will never run must
              // not prompt. A model that keeps retrying the blocked call
              // stops the turn; the rest of this batch still pairs, it
              // just never runs.
              final stop = breaker.registerBlocked(call.name, call.input);
              result = ToolResult(breaker.blockedMessage(call.name, call.input),
                  isError: true);
              if (stop != null) {
                breakerStop = stop;
                dispatchStopped = true;
              }
            } else {
              ctx
                ..call = call
                ..decision = const Decision.allow();
              String? deniedBy;
              var guardFailed = false;
              final guardWatch = Stopwatch()..start();
              try {
                ctx = await _phase(
                  ctx,
                  'beforeToolCall',
                  (p, c) => p.beforeToolCall(c),
                  keep: (p, c) {
                    if (c.decision.kind != DecisionKind.allow) {
                      deniedBy = p.id; // first non-allow decides
                    }
                  },
                  stopWhen: (c) => c.decision.kind != DecisionKind.allow,
                  timings: guardTimings,
                );
              } on _PhaseFailed {
                // Fail closed: the guarded call never executes, the batch
                // stops here, and the error result below keeps pairing.
                guardFailed = true;
                dispatchStopped = true;
              } finally {
                guardMs = guardWatch.elapsedMilliseconds;
              }
              if (guardFailed) {
                result = ToolResult(
                    'tool guard failed: ${call.name} was not executed',
                    isError: true);
              } else {
                final decision = ctx.decision;
                final exec = _executors[call.name];
                if (_cancel.cancelled) {
                  result =
                      ToolResult('cancelled: ${_cancel.reason}', isError: true);
                } else if (_inputs.isNotEmpty) {
                  result = ToolResult('not executed: new user input received',
                      isError: true);
                } else if (deniedBy != null) {
                  result = decision.replacement ??
                      ToolResult('denied by $deniedBy: ${decision.reason}',
                          isError: true);
                } else if (exec == null) {
                  result =
                      ToolResult('no executor for ${call.name}', isError: true);
                } else {
                  final cancel = _cancel;
                  var active = true;
                  _toolActivity.add(ToolStarted(call));
                  final executionWatch = Stopwatch()..start();
                  try {
                    var recorded = await exec(
                        call.input,
                        ToolExecutionContext(
                          isCancelled: () => cancel.cancelled,
                          whenCancelled: cancel.whenCancelled,
                          whenInputPending: _inputPending.future,
                          progress: (status) {
                            if (active &&
                                !cancel.cancelled &&
                                status.isNotEmpty) {
                              _toolActivity.add(ToolProgress(call, status));
                            }
                          },
                          report: (text, {isError = false}) {
                            if (active &&
                                !cancel.cancelled &&
                                text.isNotEmpty) {
                              _toolActivity.add(
                                  ToolOutput(call, text, isError: isError));
                            }
                          },
                        ));
                    executionMs = executionWatch.elapsedMilliseconds;
                    ctx.toolResult = recorded;
                    final resultWatch = Stopwatch()..start();
                    var resultPhaseFailed = false;
                    try {
                      ctx = await _phase(ctx, 'afterToolResult',
                          (p, c) => p.afterToolResult(c));
                    } on _PhaseFailed {
                      // The executed tool is never retried and its side
                      // effect already happened once: record a
                      // conservative error result instead of the possibly
                      // untransformed one, and stop this batch. Pairing
                      // holds; the turn continues to the next round.
                      resultPhaseFailed = true;
                      dispatchStopped = true;
                    } finally {
                      resultHookMs = resultWatch.elapsedMilliseconds;
                    }
                    if (resultPhaseFailed) {
                      result = ToolResult(
                          'result phase failed: the recorded result is not '
                          'trustworthy',
                          isError: true);
                    } else {
                      recorded = ctx.toolResult ?? recorded;
                      result = recorded;
                    }
                  } catch (e) {
                    result = ToolResult('tool threw: $e', isError: true);
                  } finally {
                    executionMs ??= executionWatch.elapsedMilliseconds;
                    active = false;
                  }
                  // Only an executed call has an outcome worth remembering:
                  // the breaker counts identical failing executions.
                  breaker.recordExecution(call.name, call.input, result);
                  final limiter = _resultLimiter;
                  if (limiter != null) {
                    result = limiter(call, result);
                    limited = true;
                  }
                  _toolActivity.add(ToolFinished(call, result));
                }
              }
            }
          }

          final limiter = _resultLimiter;
          if (!limited && limiter != null) result = limiter(call, result);

          // Step 5: append the result. Pairing holds even for a cancelled,
          // denied or skipped call: the core writes a result that says so.
          final message = Message(role: Role.user, content: [
            ToolResultBlock(
                toolUseId: call.id,
                content: result.content,
                images: result.images,
                loadedTools: result.loadedTools,
                isError: result.isError,
                elapsedMs: result.elapsed?.inMilliseconds,
                guardMs: guardMs,
                executionMs: executionMs,
                resultHookMs: resultHookMs,
                timingsMs: {...guardTimings, ...result.timingsMs}),
          ]);
          _append(MessageAppendedEntry(
              turnId: turnId, message: message, at: _now()));
          appended.add(message);
        }

        // The breaker's hard stop: the model retried a blocked call once
        // too often and the turn ends here, visibly, with the tool name,
        // the counts and the last error in the outcome detail.
        if (breakerStop != null) {
          return await finish(StopReason.error, breakerStop);
        }

        // The pinning invariant: the live tool set still matches the pinned
        // set. A plugin that left is not a change — its tools became
        // undispatchable, which the liveness check handled. Anything else is.
        final livePinned = {
          for (final name in pinnedMap.keys)
            if (_byId.containsKey(ownerOf[name]!)) name
        };
        final now = {
          for (final p in _inOrder())
            for (final t in p.tools) t.name
        };
        if (now.length != livePinned.length || !now.containsAll(livePinned)) {
          return await finish(StopReason.error, 'tools-changed mid-turn');
        }
      }
    } on _PhaseFailed catch (failure) {
      return await finish(StopReason.error, failure.failure.toString());
    } catch (e) {
      // No path may leave a started turn open in the log, this one
      // included: end it as an error and let the caller see the throw.
      _inTurn = false;
      _appendCrashEnd(turnId, usage);
      rethrow;
    }
  }
}
