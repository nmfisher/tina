/// Size-triggered compaction: when a request would carry too much
/// conversation, summarize the old half into the log's `Compacted` entry
/// and let the derive splice it back as one synthetic message.
///
/// The old engine summarized with a dedicated request and rewrote its
/// history in place. This port keeps the behaviour — a summary request,
/// a fixed prompt, recent turns kept intact — and moves the truth: the
/// log stays append-only and the [CompactedEntry] written by
/// `AgentLoop.compact` is what a resume derives from, so a compacted
/// session survives a store round trip by construction (slice 2).
///
/// No new hook: the loop's phases are sync, and compaction is a
/// between-turns operation — `onTurnEnd` runs after the turn is closed
/// in the log, which is exactly when `compact` accepts work. Like the
/// tools plugin, this plugin takes the loop at mount (`AgentPlugin.mountOn`,
/// the seam the host already honors) and uses it for nothing else.
library;

import 'dart:async';
import 'dart:convert';
import 'package:tina_engine_2/tina_engine_2.dart';

import 'compaction_window.dart';

/// What size the request must reach before compaction fires, in input
/// tokens — explicit configuration, never a magic number in the flow.
/// A second knob bounds the estimation error: after a compaction the
/// next trigger is recomputed from what remains, so a borderline request
/// does not thrash.
///
/// Both size knobs default to null: unset means window-derived — the
/// trigger at [compactionWindowTriggerFraction] of the active model's
/// context window and the kept tail at [compactionWindowKeepRecentFraction]
/// (floored at [compactionMinKeptRecentTokens]), resolved live each turn
/// through the plugin's [CompactionPlugin.readContextWindow] seam. An
/// unknown window falls back to the historical fixed defaults
/// ([compactionFallbackThresholdTokens] / [compactionMinKeptRecentTokens]);
/// compaction is never silently disabled by an unresolvable window.
class CompactionConfig {
  const CompactionConfig({
    this.thresholdTokens,
    this.overThresholdMargin = 1.0,
    this.keepRecentTokens,
    this.minMessagesToCompact = 4,
  }) : assert(keepRecentTokens == null || keepRecentTokens >= 0);

  /// Estimated input tokens a request may carry before the older half is
  /// summarized. Null derives the trigger from the active model's
  /// context window each turn. An explicit 0 disables compaction
  /// entirely (negative values too, by the same `<= 0` rule).
  final int? thresholdTokens;

  /// Compaction fires at `thresholdTokens * overThresholdMargin`, and the
  /// next trigger level is recomputed from what remains — slack for an
  /// estimator that can only guess. Must be >= 1.0.
  final double overThresholdMargin;

  /// How many estimated transcript tokens of the most recent history
  /// stay verbatim. Null scales the budget with the active model's
  /// context window (floored at [compactionMinKeptRecentTokens]). The
  /// split walks back from the newest message until this budget is
  /// spent, then snaps to a turn boundary — a tool pair is never
  /// severed. When the whole transcript fits the budget, only the
  /// newest exchange stays; when there is a single exchange, it too
  /// is summarized.
  final int? keepRecentTokens;

  /// Fewer derived messages than this and there is nothing worth
  /// summarizing — compacting would spend a request to shrink almost
  /// nothing. The automatic trigger only; `/compact` bypasses it.
  final int minMessagesToCompact;

  /// Deprecated count-based tail: kept only so old callers compile.
  /// The split no longer counts turns.
  @Deprecated('Use keepRecentTokens — the split is token-budgeted now.')
  final int keepRecentTurns = 2;
}

/// The request the summarizer sends: a fixed persona (terse markdown,
/// the facts a later session needs), then the messages being summarized
/// with one instruction to close. The core owns no prompt text; this is
/// the plugin's section, sent as the summary request's system prompt —
/// it never enters the session's own prompt.
String compactionSummarySystemPrompt() => '''
You are summarizing a coding-assistant conversation for context
preservation. Output ONLY a prose summary — no preamble, no closing, no tool calls or serialized tool-call markup.
Use terse markdown bullets, <= 400 words. Preserve:
- file paths the user or assistant referenced or edited
- decisions taken and the reason behind them
- unresolved questions or pending work
- errors encountered and how they were resolved
Omit pleasantries and reasoning that did not lead anywhere.
''';

/// The marker that opens a summary message, so a later split never
/// counts a synthetic summary as the start of a real turn.
const compactionSummaryMarker = '[earlier conversation summarized]\n\n';

/// The summary prompt's word ceiling. The checkpoint that replaces a
/// summarized range is reserved at this size when weighing how much
/// space the compaction actually frees.
const int compactionSummaryWordLimit = 400;

/// Serialized characters per reserved summary word, including the
/// separating whitespace. A plain word averages fewer; the reserve errs
/// on the side of not compacting a range whose checkpoint would make
/// the request larger.
const int _summaryWordChars = 6;

/// Estimate a request's input size in tokens by its full serialized
/// form — the system prompt, every message (tool-call inputs and images
/// included) and the tool schemas — through the same function the
/// provider policy uses to refuse an oversized request before sending
/// it. The two MUST agree: a trigger that undercounts what the policy
/// counts lets a request pass every check and fail at the provider.
///
/// [estimateTranscriptTokensChars] stays the transcript-text gauge for
/// the split arithmetic below (a message's share of the kept tail,
/// which is about transcript text and is pinned by its own tests).
final estimateInputTokens = estimateRequestTokensUtf8For;

/// The loop's prompt join: empty sections contribute nothing, the rest
/// are separated by a blank line. Mirrors `AgentLoop._joinSections` so the
/// size measured here is the string the request carries.
String _joinSections(List<String> sections) =>
    [for (final s in sections) if (s.isNotEmpty) s].join('\n\n');

/// One split candidate: replace derived-message positions `from..to`
/// with the summary, keep `to + 1..` verbatim.
class _Split {
  _Split(this.from, this.to);
  final int from;
  final int to;
}

/// The plugin. Takes the [AgentLoop] at mount, checks the derived
/// request size at each turn's end, and — over the threshold —
/// summarizes the older half with one extra provider request and writes
/// the `Compacted` entry through `loop.compact`. A failed summary is a
/// silent skip: the next turn re-checks, nothing is lost.
final class CompactionPlugin extends AgentPlugin {
  CompactionPlugin({
    this.config = const CompactionConfig(),
    this.terminal,
    this.id = 'tina/auto-compact',
    this.canCompact,
    this.hasRestoredProjection,
    this.readContextWindow,
    this.readThresholdOverride,
    this.readUncachedThreshold,
    this.readOverflowEnabled,
  }) : assert(config.overThresholdMargin >= 1.0);

  @override
  final String id;

  /// Before the working-context projection (`tina/dynamic-context`, order 800)
  /// and after everything else that shapes a request's size.
  ///
  /// The projection matters: when it serves a boundary splice — it owns
  /// the view the request is built from — the request must be rebuilt
  /// from its refreshed view, which only its own `beforeModelCall` does;
  /// running after it, this plugin's post-compaction refresh would hand
  /// the request the raw core derive instead (the native composition
  /// never met this: compaction is paused while agent-managed context is
  /// active; the wasm composition mounts the context plugin without the
  /// mirror and compacts through it). The context budget's estimate is
  /// then computed on the compacted request — the right order for it
  /// too. A projection that serves boundary compactions must run after
  /// this plugin.
  @override
  int get order => 700;

  final CompactionConfig config;
  final Terminal? terminal;

  /// Host coordination with another context policy. Defaults to enabled.
  /// Consult the loaded policy, not settings pending a restart.
  final bool Function()? canCompact;

  /// Whether a restored projection already owns a snapshot of the history.
  /// Evaluated on mount, before dependent plugins need to be mounted.
  final bool Function(List<SessionEntry> log)? hasRestoredProjection;

  /// The active model's context window in tokens, or null when the
  /// composition cannot resolve it (unknown model, no descriptor).
  /// Read LIVE each turn and at each `/compact`, so a `/model` switch
  /// is honored without a restart. Null keeps the safe fixed defaults.
  final int? Function()? readContextWindow;

  /// The user's absolute trigger override in tokens, or null when the
  /// setting has no written value (window-derived). A written 0
  /// disables automatic compaction, matching the explicit config's
  /// `thresholdTokens <= 0` semantics. Read live each turn.
  final int? Function()? readThresholdOverride;
  final int Function()? readUncachedThreshold;
  int _uncachedRetryAbove = 0;
  String? _uncachedModel;

  /// Whether the projected-overflow compaction is on (the
  /// `tina/auto-compact/compact_on_overflow` setting). Defaults to on.
  final bool Function()? readOverflowEnabled;
  @override
  List<Command> get commands => [
        Command(
            name: 'compact',
            description: 'summarize conversation history now',
            cancel: () => _summaryCancel?.cancel('compaction cancelled'),
            handler: (_) async {
              if (!(canCompact?.call() ?? true)) {
                terminal?.writeln('Compaction is paused while agent-managed '
                    'context is active. Edit the context file instead.');
                return;
              }
              if (_projectionServed) {
                terminal?.writeln('Compaction stands down: the working '
                    'context already served one compaction this session and '
                    'cannot take another. Start a new session and carry the '
                    'task over when the context fills.');
                return;
              }
              final loop = _loop;
              if (loop == null) return;
              final cancel = _summaryCancel = CancelToken();
              try {
                await loop.betweenTurns(() async {
                  if (cancel.cancelled) return;
                  final view = loop.derive();
                  final split = _splitAtTokenBoundary(view.messages, _keepTokens());
                  if (split == null) {
                    terminal?.writeln(
                        'Nothing to compact: the transcript has no text to '
                        'summarize yet. Keep working — /compact can '
                        'summarize once exchanges exist.');
                    return;
                  }
                  // The manual path fits its summary request like the
                  // automatic one: a session already past its window is
                  // exactly when a user runs /compact, and a summary
                  // request carrying the whole over-full history could
                  // never be served.
                  final fitted = _fitSummaryBudget(view.messages, split);
                  if (fitted == null) {
                    terminal?.writeln('No new history fits the summary request.');
                    return;
                  }
                  if (fitted.to < split.to) {
                    terminal?.writeln(
                        'Compacting the oldest ${fitted.to - fitted.from + 1} '
                        'messages that fit the context window; run /compact '
                        'again for the rest.');
                  }
                  final summary = await _summarize(loop,
                      view.messages.sublist(fitted.from, fitted.to + 1),
                      cancel);
                  if (_loop != loop || cancel.cancelled) return;
                  if (summary == null) {
                    terminal?.writeln('Compaction failed; history retained.');
                    return;
                  }
                  _projectionServed = loop.compact(fitted.from, fitted.to,
                      '$compactionSummaryMarker$summary');
                  terminal?.writeln('Conversation compacted.');
                });
              } finally {
                if (identical(_summaryCancel, cancel)) _summaryCancel = null;
              }
            })
      ];

  AgentLoop? _loop;
  CancelToken? _summaryCancel;
  (LlmProvider, Request)? _lastRequest;

  @override
  void closeSession() {
    _summaryCancel?.cancel('session closed');
    _loop = null;
    _lastRequest = null;
  }

  /// Where the next trigger sits. Recomputed after each compaction from
  /// what remains, so a borderline request does not thrash; reset when
  /// the resolved threshold changes (a `/model` switch, a settings
  /// write), so a smaller window's trigger applies immediately instead
  /// of waiting for the old, larger level.
  double _nextTrigger = 0;

  /// A [MessageProjection] served a compaction this session: the view
  /// the request is built from is projection-owned (the wasm
  /// composition mounts `tina/dynamic-context` on every session), and by the
  /// projection contract it serves ONE splice — its view has diverged
  /// from the core derive ever after, so a later splice is refused and
  /// the between-turns trigger would address positions it no longer
  /// holds. Both triggers stand down for the rest of the session; a
  /// request that still cannot fit is the policy's to refuse, loudly.
  /// (Natively this never arises: compaction is paused while
  /// agent-managed context is active.)
  bool _projectionServed = false;

  /// The threshold the current [_nextTrigger] was derived from —
  /// change detection for the live window/override reads.
  double? _triggerBase;

  @override
  void mountOn(AgentLoop loop) {
    _loop = loop;
    _projectionServed = hasRestoredProjection?.call(loop.log) ?? false;
    _triggerBase = _baseThreshold();
    _nextTrigger = _triggerBase! * config.overThresholdMargin;
  }

  /// The trigger before the anti-thrash margin: the explicit config
  /// value when set, else the setting override, else the live window
  /// fraction, else the safe fixed fallback. `<= 0` disables the
  /// automatic trigger (the config's explicit rule wins over everything).
  double _baseThreshold() {
    final explicit = config.thresholdTokens;
    if (explicit != null) return explicit.toDouble();
    final window = readContextWindow?.call();
    return effectiveCompactionThreshold(
      contextWindow: window,
      overrideTokens: readThresholdOverride?.call(),
    ).toDouble();
  }

  /// The kept-recent budget: the explicit config value when set, else
  /// scaled to the live window, floored at the historical minimum.
  int _keepTokens() {
    final explicit = config.keepRecentTokens;
    if (explicit != null) return explicit;
    return effectiveKeptRecentTokens(contextWindow: readContextWindow?.call());
  }

  /// Before each model request: when the request as the context holds it
  /// would not fit the model's window, compact NOW, at the boundary —
  /// every tool pair is closed and the request is not yet built — and
  /// hand the request the compacted view. This is the trigger the
  /// between-turns check cannot cover: a tool-looping turn grows with
  /// every round and never ends before the ceiling. One compaction per
  /// boundary; a request that still does not fit afterwards is the
  /// policy's to refuse before sending. It stands down when the
  /// overflow knob is off, when automatic compaction is disabled outright
  /// (a threshold of 0 — the user asked for no automatic compaction, and
  /// gets the loud failure instead), when another context policy has the
  /// floor, or against an unknown window (nothing to project against;
  /// the turn-end trigger still runs on its fixed fallback).
  @override
  Future<void> beforeModelCall(TurnContext c) async {
    final loop = _loop;
    // An earlier hook can enqueue a steer without cancelling the turn.
    // The loop drains that queue only after all boundary hooks return.
    if (loop == null || c.cancelled || c.stopRequest != null ||
        loop.pendingInputCount != 0) return;
    if (!(readOverflowEnabled?.call() ?? true)) return;
    if (_baseThreshold() <= 0) return;
    if (!(canCompact?.call() ?? true)) return;
    if (_projectionServed) return; // a projection-owned view: served once
    final window = readContextWindow?.call();
    // The FULL request as the policy's guard will size it — system
    // sections, messages (tool-call inputs and images included), pending
    // session context, the request tail and the pinned tool schemas.
    // And a fraction of the window, not the window itself: the gauge is
    // bytes / 4, and a provider's tokenizer reads JSON, code and
    // non-Latin text denser than that, so a request admitted at exactly
    // the window can still be refused before compaction ever ran.
    final estimate = estimateInputTokens(
      system: _joinSections(c.promptSections),
      messages: [
        ...c.messages,
        ...c.pendingSessionContext(),
        ...c.requestTail,
      ],
      tools: c.pinnedTools,
    );
    final uncachedLimit = readUncachedThreshold?.call() ?? 120000;
    final model = loop.provider.model;
    if (model != _uncachedModel) {
      _uncachedModel = model;
      _uncachedRetryAbove = 0;
    }
    final uncached = _latestUncachedInput(loop, model);
    final efficiency = uncachedLimit > 0 &&
        uncached >= uncachedLimit &&
        uncached >= _uncachedRetryAbove;
    final overflow = window != null &&
        window > 0 &&
        estimate > window * compactionBoundaryFraction;
    if (!overflow && !efficiency) return;
    final view = loop.derive();
    final keep = efficiency && _keepTokens() > uncachedLimit ~/ 4
        ? uncachedLimit ~/ 4
        : _keepTokens();
    final candidate =
        _splitAtTokenBoundary(view.messages, keep, allowInsideTurn: efficiency);
    if (candidate == null) return;
    // The loop appends the original input first, even on a tool-heavy
    // turn. Preserve that exact message across every boundary splice.
    final input = loop.log.whereType<MessageAppendedEntry>()
        .where((e) => e.turnId == view.pendingTurnId).firstOrNull?.message;
    final index = view.messages.indexWhere((m) => identical(m, input));
    if (index < 0) return;
    final split = _boundarySplit(view.messages, candidate, index,
        overflow ? estimate - (window * compactionBoundaryFraction).floor() : 0);
    if (split == null) return; // nothing to summarize: the policy refuses
    final cancel = _summaryCancel = CancelToken();
    unawaited(c.whenCancelled.then((_) => cancel.cancel('turn cancelled')));
    try {
      final changed = await _compact(loop, view.messages, split, cancel);
      if (efficiency) {
        _uncachedRetryAbove = changed ? 0 : (uncached * 1.2).ceil();
      }
    } finally {
      if (identical(_summaryCancel, cancel)) _summaryCancel = null;
    }
    if (c.cancelled || cancel.cancelled || _loop != loop) return;
    // A projection served the splice: it owns the view the request is
    // built from, and its own `beforeModelCall` — after this one, by
    // the order contract — rebuilds the request from it. The core
    // derive is not that view; overwriting with it would send the
    // uncompacted history.
    if (_projectionServed) return;
    // The request is built from the context's copy: give it the view as
    // the derive now splices it, summary in place of the old half.
    c.messages = List.of(loop.derive().messages);
  }

  // Use only a measured acting-model request since the most recent splice.
  // Classifier and summarizer usage must not trigger another compaction.
  int _latestUncachedInput(AgentLoop loop, String model) {
    for (final entry in loop.log.reversed) {
      if (entry is CompactedEntry || entry is ContextClearedEntry) break;
      if (entry is UsageRecordedEntry &&
          entry.model == model &&
          (entry.purpose == 'agent' || entry.purpose == 'child')) {
        final usage = entry.usage;
        return usage.cacheReadInputTokens == 0 &&
                usage.cacheCreationInputTokens == 0
            ? usage.inputTokens
            : 0;
      }
    }
    return 0;
  }

  @override
  Future<void> onTurnEnd(TurnContext c) async {
    if (c.cancelled || c.outcome?.stopReason == StopReason.cancelled) return;
    final loop = _loop;
    if (loop == null) return;
    final outcome = c.outcome;
    if (outcome != null &&
        outcome.stopReason == StopReason.complete &&
        outcome.modelRequests.isNotEmpty &&
        loop.provider is PrefixCompactionProvider) {
      _lastRequest = (loop.provider, outcome.modelRequests.last);
    }
    if (!(canCompact?.call() ?? true)) return;
    if (_projectionServed) return; // a projection-owned view: served once
    // Resolve the trigger LIVE: the window follows a `/model` switch and
    // the override follows a settings write, both without a restart.
    final base = _baseThreshold();
    if (base <= 0) return;
    if (base != _triggerBase) {
      _triggerBase = base;
      _nextTrigger = base * config.overThresholdMargin;
    }
    final view = loop.derive();
    // The size of the NEXT request: the derived transcript with the real
    // system prompt and tool schemas the turn just sent — the loop's own
    // SessionSettings.systemPrompt is empty in the assembly (the prompt
    // arrives as plugin sections), and tool schemas are part of what the
    // provider counts. Measured through the same serialized-request gauge
    // the policy refuses with, so a trigger and a refusal can never
    // disagree about how large a request is.
    final lastRequest = outcome != null && outcome.modelRequests.isNotEmpty
        ? outcome.modelRequests.last
        : null;
    final system = lastRequest?.systemPrompt ?? _joinSections(c.promptSections);
    final tools = lastRequest?.tools ?? c.pinnedTools;
    final estimate = estimateInputTokens(
      system: system,
      messages: view.messages,
      tools: tools,
    );
    if (estimate < _nextTrigger) return;
    if (view.messages.length < config.minMessagesToCompact) return;

    final candidate = _splitAtTokenBoundary(view.messages, _keepTokens());
    if (candidate == null) return;
    final split = _fitSummaryBudget(view.messages, candidate);
    if (split == null) return;
    // A failed turn may still need the original question on retry.
    if (outcome?.stopReason == StopReason.error &&
        split.to >= (_turnStarts(view.messages).lastOrNull ?? 0)) return;

    final cancel = _summaryCancel = CancelToken();
    unawaited(c.whenCancelled.then((_) => cancel.cancel('turn cancelled')));
    bool compacted;
    try {
      compacted = await _compact(loop, view.messages, split, cancel);
    } finally {
      if (identical(_summaryCancel, cancel)) _summaryCancel = null;
    }
    // Only a compaction that actually replaced history moves the trigger
    // level: the level for the next firing is today's size times the
    // margin, so the history must grow back before the trigger fires
    // again (a borderline request does not thrash). A failed summary
    // leaves the level where it was, so the next turn end re-checks the
    // same history instead of waiting for it to grow back to today's
    // size.
    if (compacted) _nextTrigger = estimate * config.overThresholdMargin;
  }

  /// The split that keeps roughly [keepTokens] estimated transcript
  /// tokens of recent history verbatim. Synthetic messages — summaries
  /// and splice notices — are history like any other: they never anchor
  /// the kept tail, but they do spend the budget, so a compacted session
  /// re-compacts instead of declining.
  ///
  /// Boundary selection, newest-first:
  /// 1. walk back until [keepTokens] are spent, dropping only whole
  ///    messages;
  /// 2. snap forward to the nearest turn start (real, text-bearing user
  ///    message) at or inside the cutoff, so a turn's tool pairs can
  ///    never be severed;
  /// 3. everything fits — keep only the newest exchange (from the
  ///    newest real user message), so a summary never duplicates the
  ///    whole conversation beside itself;
  /// 4. a single exchange, or a newest exchange over budget — summarize
  ///    everything, keep nothing.
  ///
  /// Returns null only when nothing has text to summarize.
  _Split? _splitAtTokenBoundary(List<Message> messages, int keepTokens,
      {bool allowInsideTurn = false}) {
    final startsTurn = _turnStarts(messages);
    if (startsTurn.isEmpty &&
        !(messages.length > 1 && messages.first.isSynthetic)) return null;

    var budget = keepTokens;
    var cutoff = 0; // messages[cutoff..] is the candidate kept tail.
    for (var i = messages.length - 1; i >= 0; i--) {
      budget -= estimateTranscriptMessageChars(messages[i]) ~/ 4;
      if (budget < 0) {
        cutoff = i + 1;
        break;
      }
      cutoff = i;
    }

    // Snap the cutoff up to a turn start so a tool pair stays whole.
    // Only when something is actually being dropped — a cutoff of 0
    // means the budget swallowed the whole transcript and the fallback
    // below chooses the kept tail.
    if (cutoff > 0) {
      if (allowInsideTurn) {
        // Keep recent closed exchanges inside an active tool-heavy turn.
        // Advance to the next boundary with no unpaired tool call.
        final pending = <String>{};
        for (var i = 0; i < messages.length - 1; i++) {
          for (final block in messages[i].content) {
            if (block is ToolUseBlock) pending.add(block.id);
            if (block is ToolResultBlock) pending.remove(block.toolUseId);
          }
          if (i + 1 >= cutoff && pending.isEmpty) return _Split(0, i);
        }
      }
      for (var i = cutoff; i < messages.length; i++) {
        if (startsTurn.contains(i)) return _Split(0, i - 1);
      }
      return _Split(0, messages.length - 1);
    }

    // Everything fit the budget. Keeping the whole conversation beside
    // the summary would duplicate it — fall back to the newest exchange.
    for (var i = messages.length - 1; i >= 0; i--) {
      if (startsTurn.contains(i)) {
        if (i == 0) break; // a single exchange: fall through
        return _Split(0, i - 1);
      }
    }

    // One exchange, nothing older — there is still a summary to write.
    return _Split(0, messages.length - 1);
  }

  static const _closing = Message(role: Role.user, content: [
    TextBlock('Summarize the conversation above following the system instructions.'),
  ]);

  /// Estimated serialized tokens of the checkpoint message that will replace
  /// `messages[split.from..split.to]`: the exact [conversationCheckpoint]
  /// shape, carrying the tools the range would activate, with the summary
  /// prose reserved at [compactionSummaryWordLimit]. Measured through the
  /// same gauge as the request, so subtracting it from the raw range size is
  /// the net recovery.
  int _summaryReplacementSize(List<Message> messages, _Split split) {
    final replacement = conversationCheckpoint(
      '$compactionSummaryMarker${'x' * (compactionSummaryWordLimit * _summaryWordChars)}',
      messages.sublist(split.from, split.to + 1),
    );
    return estimateInputTokens(
        system: '', messages: [replacement], tools: const []);
  }

  // Prefer older history when replacing it can recover the boundary
  // headroom. A short prefix can otherwise consume the only summary call
  // while all the bulk is in completed tool batches after the active input.
  // Selection weighs the net recovery: the raw range minus the checkpoint
  // that replaces it. A range whose summary would consume as much room as
  // it frees (or more) is not chosen — compacting it would leave the request
  // over the boundary, or larger than before.
  _Split? _boundarySplit(
      List<Message> messages, _Split candidate, int input, int needed) {
    int rawSize(_Split split) => estimateInputTokens(
        system: '',
        messages: messages.sublist(split.from, split.to + 1),
        tools: const []);
    int netRecovery(_Split split) =>
        rawSize(split) - _summaryReplacementSize(messages, split);

    final older = _fitSummaryBudget(messages,
        _Split(0, candidate.to < input ? candidate.to : input - 1));
    final olderNet = older == null ? null : netRecovery(older);
    if (needed == 0) {
      if (olderNet != null && olderNet > 0) return older;
      final active = _fitSummaryBudget(
          messages, _Split(input + 1, candidate.to));
      return active != null && netRecovery(active) > 0 ? active : null;
    }
    if (input == messages.length - 1) {
      return olderNet != null && olderNet > 0 ? older : null;
    }
    if (olderNet != null && olderNet >= needed) return older;
    // The kept-recent floor can exceed the window. Fit independently of
    // that cutoff, still stopping at a closed batch within the summary budget.
    final active = _fitSummaryBudget(
        messages, _Split(input + 1, messages.length - 1));
    final activeNet = active == null ? null : netRecovery(active);
    if (activeNet != null &&
        activeNet > 0 &&
        (olderNet == null || activeNet > olderNet)) {
      return active;
    }
    return olderNet != null && olderNet > 0 ? older : null;
  }

  // Count the JSON bytes once per message, including the separator before
  // the closing prompt. Reserve the rounded-up fixed request overhead.
  _Split? _fitSummaryBudget(List<Message> messages, _Split split) {
    if (split.to < split.from) return null;
    final window = readContextWindow?.call();
    final budget = summaryHistoryBudget(window);
    var remaining = budget == null ? null : budget * 4;
    if (remaining != null && window != null) {
      final overhead = estimateInputTokens(system: compactionSummarySystemPrompt(),
          messages: const [_closing], tools: const []);
      final space = (window - overhead) * 4;
      if (space < remaining) remaining = space;
    }
    // A range may not start inside a tool pair: calls left open by the
    // verbatim prefix must close before the range starts, or their results
    // would be summarized without their calls. Advance past those results,
    // and decline when they do not close inside the range.
    final pending = <String>{};
    void track(Message m) {
      for (final block in m.content) {
        if (block is ToolUseBlock) pending.add(block.id);
        if (block is ToolResultBlock) pending.remove(block.toolUseId);
      }
    }
    for (var i = 0; i < split.from; i++) {
      track(messages[i]);
    }
    var from = split.from;
    while (pending.isNotEmpty && from <= split.to) {
      track(messages[from]);
      from++;
    }
    if (pending.isNotEmpty || from > split.to) return null;
    final starts = _turnStarts(messages);
    int? safe;
    int? exchange;
    var progress = false;
    for (var i = from; i <= split.to; i++) {
      final m = messages[i];
      if (remaining != null) {
        remaining -= utf8.encode(jsonEncode(m.toJson())).length + 1;
        if (remaining < 0) break;
      }
      if (!m.isSynthetic || !m.content.whereType<TextBlock>()
          .any((b) => b.text.startsWith(compactionSummaryMarker))) {
        progress = true;
      }
      track(m);
      if (pending.isEmpty && progress) {
        safe = i;
        if (starts.contains(i + 1)) exchange = i;
      }
    }
    if (safe == null) return null;
    // A lone question preceding an oversized batch in the only turn
    // cannot make room for that batch. Keep its instructions intact.
    if (safe == from && safe < split.to &&
        starts.length == 1 && starts.contains(safe)) return null;
    return _Split(from, safe == split.to ? safe : exchange ?? safe);
  }

  /// One compaction: the summary request for the (budget-fitted) range,
  /// then the splice. Returns true when the history actually changed — the
  /// loop appended the [CompactedEntry], or a [MessageProjection] served
  /// the splice — and false when nothing was summarized (cancelled, the
  /// summary request failed, or the loop changed under it). A projection
  /// serving it is remembered: both triggers stand down from then on (see
  /// [_projectionServed]).
  Future<bool> _compact(AgentLoop loop, List<Message> messages, _Split split,
      CancelToken cancel) async {
    final history = messages.sublist(split.from, split.to + 1);
    final summary = await _summarize(loop, history, cancel, closeWithPrompt: true);
    if (_loop != loop || cancel.cancelled || summary == null) return false;
    final served =
        loop.compact(split.from, split.to, '$compactionSummaryMarker$summary');
    if (served) _projectionServed = true;
    return true;
  }

  /// Test surface: the summary range the plugin fits for `from..to` over
  /// [messages], with the same window and budget the live path uses.
  ({int from, int to})? fitSummaryBudgetForTest(
      List<Message> messages, int from, int to) {
    final fitted = _fitSummaryBudget(messages, _Split(from, to));
    return fitted == null ? null : (from: fitted.from, to: fitted.to);
  }

  /// The derived-view indexes that start a turn: a real (non-synthetic)
  /// user message carrying at least one text block. The old engine's
  /// turn-start rule, index form.
  Set<int> _turnStarts(List<Message> messages) {
    final starts = <int>{};
    for (var i = 0; i < messages.length; i++) {
      final m = messages[i];
      if (m.role == Role.user &&
          !m.isSynthetic &&
          m.content.any((b) => b is TextBlock)) {
        starts.add(i);
      }
    }
    return starts;
  }

  Future<String?> _summarize(
      AgentLoop loop, List<Message> messages, CancelToken cancel,
      {bool closeWithPrompt = false}) async {
    final active = loop.provider;
    Future<String?> send(String system, List<Message> history,
        List<ToolSchema> tools, {bool prefix = false,
        void Function()? onInvalidMarkup}) async {
      final window = readContextWindow?.call();
      if (window != null && window > 0 &&
          estimateInputTokens(system: system, messages: history, tools: tools) > window) {
        return null;
      }
      return _readSummary(
          () => prefix
              ? (active as PrefixCompactionProvider).sendCompactionWithPrefix(
                  system: system, messages: history, tools: tools)
              : active.send(system: system, messages: history, tools: tools),
          cancel, onInvalidMarkup: onInvalidMarkup);
    }

    final last = _lastRequest;
    if (active is PrefixCompactionProvider &&
        last != null &&
        identical(last.$1, active) &&
        _matchesHistoryPrefix(last.$2, messages)) {
      final reusable = await send(last.$2.systemPrompt, [
        ...messages,
        Message(role: Role.user, content: [
          TextBlock('Summarize the preceding conversation as a handoff for a later '
              'turn. Do not call tools.\n\n${compactionSummarySystemPrompt()}'),
        ]),
      ], last.$2.tools, prefix: true);
      if (reusable != null || cancel.cancelled) return reusable;
    }
    var invalidMarkup = false;
    Future<String?> summarize({required bool retry}) => send(
        compactionSummarySystemPrompt() + (retry
            ? '\nReturn a handoff in plain Markdown bullets. Do not emit any tool syntax.'
            : ''),
        [...messages, if (closeWithPrompt || retry) _closing],
        const [], onInvalidMarkup: () => invalidMarkup = true);
    final summary = await summarize(retry: false);
    if (summary != null || !invalidMarkup || cancel.cancelled) return summary;
    return summarize(retry: true);
  }

  static bool _matchesHistoryPrefix(Request last, List<Message> history) {
    if (last.messages.isEmpty ||
        history.isEmpty ||
        history.length > last.messages.length + 1) return false;
    final shared = history.length < last.messages.length
        ? history.length
        : last.messages.length;
    for (var i = 0; i < shared; i++) {
      if (!identical(last.messages[i], history[i])) return false;
    }
    return true;
  }

  /// Consume one summary stream as text. Client tools are never dispatched
  /// here. A tool call invalidates the summary, even if it came with text.
  Future<String?> _readSummary(
      Stream<StreamEvent>? Function() send, CancelToken cancel,
      {void Function()? onInvalidMarkup}) async {
    // Recheck before every send, including a prefix fallback or a retry
    // after an invalid handoff. Cancellation callbacks run asynchronously.
    final loop = _loop;
    if (cancel.cancelled || loop == null || loop.pendingInputCount != 0 ||
        (loop.inTurn && !loop.acceptsInput)) return null;
    final buf = StringBuffer();
    var completed = false;
    StreamIterator<StreamEvent>? iterator;
    try {
      final stream = withProviderPurpose('compaction', send);
      if (stream == null) return null;
      iterator = StreamIterator(stream);
      while (!cancel.cancelled &&
          await Future.any([
            iterator.moveNext(),
            cancel.whenCancelled.then((_) => false),
          ])) {
        switch (iterator.current) {
          case TextDelta(:final text):
            buf.write(text);
          case MessageComplete(content: final blocks):
            if (blocks.any((block) => block is ToolUseBlock)) return null;
            completed = true;
            buf.clear();
            for (final b in blocks) {
              if (b is TextBlock) buf.write(b.text);
            }
          case ToolCallStart() || StreamError():
            return null;
          default:
            break;
        }
      }
    } catch (_) {
      return null;
    } finally {
      // Stop delivery immediately; transport cleanup can itself be stalled.
      unawaited(iterator?.cancel().catchError((Object _) {}));
    }
    final text = buf.toString().trim();
    // Some compatible providers return unparsed tool calls as ordinary
    // text blocks. Accepting one destroys the model's useful handoff.
    if (RegExp(
            r'<[|｜]DSML[|｜]\s*(?:calls|invoke|parameter)\b|<tool_calls?\b|<\|tool_calls?_begin\|>',
            caseSensitive: false)
        .hasMatch(text)) {
      onInvalidMarkup?.call();
      return null;
    }
    return cancel.cancelled || !completed || text.isEmpty ? null : text;
  }
}
