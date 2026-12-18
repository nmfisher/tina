/// The session's goal: the user's stated objective for this conversation,
/// injected into every request as a prompt section and — when a judge is
/// wired — assessed after each completed turn by one extra provider
/// request whose VERDICT line is recorded in the log.
///
/// Ported from the old app's goal plugin, with the truth moved onto this
/// engine's one log: the old engine kept goals in a side map mirrored
/// into the session manifest and judged through a separate scheduler
/// agent; here every change appends a [GoalChangedEntry] through
/// `AgentLoop.recordState` (the entry is the state, a resume replays it),
/// and the judge is one streaming request on the session's own provider
/// — the same shape compaction's summary request takes. The judge fires
/// only after a **complete** turn: a cancelled or errored turn is not
/// evidence of progress or failure (the old engine's turn-quality guard).
///
/// The surfaces, split the brief's way:
/// - **model-read** — the `<current-goal>` section in `onPrompt`;
/// - **user-typed** — the `/goal` command, told through the [Terminal];
/// - **the judge** — the plugin's own post-turn check, read-only, no
///   tools, never entering the transcript.
library;

import 'state.dart';

import 'dart:async';

import 'package:tina_engine_2/tina_engine_2.dart';

/// The goal text cap, so one runaway objective cannot dominate every
/// request's injected context.
const goalMaxTextLength = 500;

/// The evidence cap a recorded verdict is trimmed to.
const goalMaxEvidenceLength = 240;

/// How the judge reads the derived transcript for evidence. The digest
/// covers the last N messages and keeps assistant/tool text whole (it is
/// the turn's *content* the verdict must rest on) while capping the whole
/// digest so one turn cannot blow the judge call's size. Ported from the
/// old judge's digest, against the derive's message list instead of a
/// conversation object.
class GoalJudgeDigest {
  /// Messages of transcript reviewed (oldest first), capped.
  static const maxMessages = 24;

  /// Total characters across the digest, capped.
  static const maxChars = 12000;

  /// One assistant/tool text block, capped per block.
  static const maxBlockChars = 2400;

  /// Renders [messages] for the judge. User messages verbatim, assistant
  /// text verbatim (capped), tool activity as compact `tool: name`
  /// markers. Every emitted line — prefixes included — counts against
  /// the digest budget.
  static String build(List<Message> messages, {int maxMessages = maxMessages}) {
    final recent = messages.length <= maxMessages
        ? messages
        : messages.sublist(messages.length - maxMessages);
    final lines = <String>[];
    var budget = maxChars;

    void emit(String prefix, String text) {
      if (budget <= 0 || text.isEmpty) return;
      var line = '$prefix$text';
      final blockCap = maxBlockChars < budget ? maxBlockChars : budget;
      if (line.length > blockCap) {
        line = line.substring(0, blockCap - 1) + '…';
      }
      lines.add(line);
      budget -= line.length + 1; // +1: the join newline
    }

    for (final message in recent) {
      if (budget <= 0) break;
      switch (message.role) {
        case Role.user:
          if (message.isSynthetic) break; // a compaction summary, not a turn
          emit('user: ', _textContent(message));
        case Role.assistant:
          for (final block in message.content) {
            if (budget <= 0) break;
            if (block is ToolUseBlock) {
              emit('tool: ', block.name);
            } else if (block is TextBlock) {
              emit('assistant: ', block.text.trim());
            }
          }
      }
    }
    return lines.isEmpty ? '(no transcript)' : lines.join('\n');
  }

  static String _textContent(Message message) => message.content
      .whereType<TextBlock>()
      .map((b) => b.text.trim())
      .where((t) => t.isNotEmpty)
      .join('\n');
}

/// The judge's fixed system prompt: one VERDICT line over a goal plus a
/// transcript digest, no tools. Ported verbatim from the old judge — both
/// generations of judgment rest on the same contract.
const String goalJudgeSystemPrompt =
    'You judge whether a conversation has achieved its stated session '
    'goal. You receive the goal and a digest of the recent transcript '
    '(user asks, assistant work, tool activity). You have no tools and '
    'you do not run anything — you only read the digest.\n'
    'Answer with EXACTLY one line in this format:\n'
    'VERDICT: <yes|no|unclear> — <one-sentence evidence from the '
    'transcript>\n'
    'yes = the transcript shows the goal was fully met. no = the '
    'transcript shows it was not yet met (or the work visibly continues). '
    'unclear = the digest does not contain enough evidence either way.';

/// The judge task for [goalText] against a prebuilt [digest].
String goalJudgeTask(String goalText, String digest) =>
    'GOAL: $goalText\n\nRECENT TRANSCRIPT:\n$digest';

/// Parses the judge's answer: the first `VERDICT: <yes|no|unclear>` line,
/// with the evidence after the dash. Null when the answer is not a
/// verdict line — an unparsable answer is nothing judged, never a guess.
({GoalVerdict verdict, String evidence})? parseGoalVerdict(String text) {
  for (final rawLine in text.split('\n')) {
    final line = rawLine.trim();
    final match = RegExp(
      r'^VERDICT:\s*(yes|no|unclear)\s*[—–-]?\s*(.*)$',
      caseSensitive: false,
    ).firstMatch(line);
    if (match == null) continue;
    final word = match.group(1)!.toLowerCase();
    final evidence = match.group(2)?.trim() ?? '';
    return (
      verdict: switch (word) {
        'yes' => GoalVerdict.achieved,
        'no' => GoalVerdict.inProgress,
        _ => GoalVerdict.uncertain,
      },
      evidence: evidence.isEmpty ? '(no evidence given)' : evidence,
    );
  }
  return null;
}

/// One judge assessment: streams one request on [provider], reads the
/// answer the way the loop reads a turn (transcript text comes from
/// `MessageComplete`, deltas are the live form), parses the verdict.
/// Null when nothing could be judged — a failed call or an unparsable
/// answer. Never throws.
Future<({GoalVerdict verdict, String evidence})?> judgeGoal({
  required LlmProvider provider,
  required String goalText,
  required String digest,
  required CancelToken cancel,
}) async {
  if (cancel.cancelled) return null;
  StreamIterator<StreamEvent>? iterator;
  // Deltas are the live form of the answer, the complete message the
  // answer itself; kept apart so a provider that emits both does not
  // double the text — a doubled VERDICT line doubled its evidence, which
  // the run's result now shows the user.
  final deltas = StringBuffer(), complete = StringBuffer();
  try {
    iterator = StreamIterator(provider.send(
      system: goalJudgeSystemPrompt,
      messages: [
        Message(
          role: Role.user,
          content: [TextBlock(goalJudgeTask(goalText, digest))],
        ),
      ],
      tools: const [],
    ));
    while (!cancel.cancelled &&
        await Future.any([
          iterator.moveNext(),
          cancel.whenCancelled.then((_) => false),
        ])) {
      final event = iterator.current;
      switch (event) {
        case TextDelta(:final text):
          deltas.write(text);
        case MessageComplete(content: final blocks):
          for (final b in blocks) {
            if (b is TextBlock) complete.write(b.text);
          }
        case StreamError():
          return null;
        default:
          break;
      }
    }
  } catch (_) {
    return null;
  } finally {
    // A stalled transport must not hold cancellation or shutdown open.
    unawaited(iterator?.cancel().catchError((Object _) {}));
  }
  if (cancel.cancelled) return null;
  return parseGoalVerdict(
      complete.isEmpty ? deltas.toString() : complete.toString());
}

/// Renders the model-facing section. Returns '' for no goal — a section
/// that says "there is no goal" is noise, and the join drops empties.
String goalSection(SessionGoal? goal) {
  if (goal == null) return '';
  final buffer = StringBuffer(
    '<current-goal>\n'
    'This conversation has a session goal, set by the user via /goal.\n'
    'Keep it in mind for every request in this conversation: steer each '
    'turn toward it, and say so explicitly when you believe it is fully '
    'met.\n',
  );
  buffer.writeln('Goal: ${goal.text}');
  if (goal.hasVerdict) {
    buffer.writeln(switch (goal.verdict) {
      GoalVerdict.achieved =>
        'The goal judge last marked this goal ACHIEVED (${goal.evidence}). '
            'If the user keeps working, treat further turns as '
            'verification or a new related objective, not a re-open.',
      GoalVerdict.uncertain =>
        'The goal judge last could not tell whether this goal is met '
            '(${goal.evidence}). Address the ambiguity directly.',
      GoalVerdict.inProgress =>
        'The goal judge last assessed this goal as still in progress '
            '(${goal.evidence}).',
      GoalVerdict.none => '',
    });
  }
  buffer.writeln('</current-goal>');
  return buffer.toString();
}

/// What a stalled turn gets instead of the generic continuation: a
/// complete turn with no reply and no tool result did nothing the judge
/// could see, so the next input says so and asks for action — once.
const emptyTurnContinuation =
    'You produced no output and ran no tool on the last turn. Act now: '
    'take the next step toward the goal and run it, or state exactly what '
    'blocks you.';

/// A complete turn that did nothing: no reply text and no tool result.
bool isEmptyTurn(Outcome outcome) =>
    outcome.stopReason == StopReason.complete &&
    outcome.detail.trim().isEmpty &&
    !outcome.messages
        .any((m) => m.content.any((b) => b is ToolResultBlock));

/// How a headless goal run ([GoalsPlugin.runToGoal]) ended — one value per
/// thing a caller must tell apart. The operation carries it on the result
/// as a `SessionResult.reason` key and the CLI gives each its exit code,
/// so "not achieved", "nothing was judged" and "a turn died" are never
/// the same number.
enum GoalRunOutcome {
  /// The judge ruled the goal achieved.
  achieved,

  /// The judge ruled it not verified (an unclear verdict): a genuine
  /// verdict after the work, its evidence in the result's detail.
  notAchieved,

  /// The turn bound was reached while the judge still reported progress.
  maxTurns,

  /// The judge call failed or its answer was not a verdict line: nothing
  /// was judged. Worth a retry; says nothing about the work.
  judgeFailed,

  /// A turn ended on the error stop reason (provider error, the tool
  /// breaker, tools changed mid-turn) before the judge could run.
  turnFailed,

  /// Cancelled, stopped by the session, or the goal was replaced or the
  /// plugin closed under the run.
  cancelled,
}

/// The end of one goal run: the [outcome], how many turns were sent, and
/// the sentence a user reads for it — empty for [GoalRunOutcome.achieved]
/// and [GoalRunOutcome.cancelled].
final class GoalRunResult {
  const GoalRunResult(this.outcome, {required this.turns, this.detail = ''});
  final GoalRunOutcome outcome;

  /// Turns this run sent. The CLI's status file records a different
  /// number under the same name — the session log's turn count at exit
  /// (earlier turns included under `--continue`) — because this one does
  /// not cross the result boundary.
  final int turns;
  final String detail;
}

/// How one judge assessment ended. Only [verdict] and [unchanged] mean the
/// goal was judged; [failed] (the call failed or the answer was not a
/// verdict line) and [superseded] (the run was cancelled, the goal
/// replaced or the plugin closed while the check was in flight) do not.
enum _Judgment { verdict, unchanged, failed, superseded }

/// The plugin: owns the section, the command and the judge; mounts
/// itself onto the loop; keeps [goal] current from the log.
final class GoalsPlugin extends AgentPlugin {
  GoalsPlugin({
    this.id = 'tina/goals',
    this.order = 25,
    this.judge = judgeGoal,
    this.terminal,
  });

  @override
  final String id;

  /// After the tools and plans plugins.
  @override
  final int order;

  /// The judge call itself, injectable for tests — the default streams
  /// the real request on the session's provider.
  final Future<({GoalVerdict verdict, String evidence})?> Function({
    required LlmProvider provider,
    required String goalText,
    required String digest,
    required CancelToken cancel,
  }) judge;

  final Terminal? terminal;

  /// The goal now, as the log's latest [GoalChangedEntry] carries it.
  /// Null when no goal is set.
  SessionGoal? goal;

  AgentLoop? _loop;
  void Function(PluginStateEntry)? _writer;
  int? _subscription;
  bool _closed = false;
  CancelToken? _judgeCancel;
  CancelToken? _runCancel;
  Future<_Judgment>? _pendingJudgment;
  final _judgments = <Future<_Judgment>>{};

  @override
  List<ToolSchema> get tools => const [];

  @override
  void beforeModelCall(TurnContext c) {
    c.sessionContext[id] = goalSection(goal);
  }

  /// Mount: replay the log into [goal], register nothing (the judge is
  /// not a tool), and arm the post-turn judge. The judge work runs off
  /// the turn's own completion, so it subscribes to the log rather than
  /// hooking `onTurnEnd`: a judge request must never delay the turn's
  /// outcome reaching the user.
  @override
  void mountOn(AgentLoop loop) {
    if (_loop != null) return;
    _loop = loop;
    _writer = loop.stateWriter(id);
    void restoreGoal() {
      final latest = activeLog(loop.log)
          .whereType<PluginStateEntry>()
          .where(GoalChangedEntry.matches)
          .map(GoalChangedEntry.decode)
          .lastOrNull;
      goal = latest == null || latest.text.isEmpty
          ? null
          : SessionGoal(text: latest.text, verdict: latest.verdict, evidence: latest.evidence);
    }
    restoreGoal();
    _subscription = loop.subscribe((entry, event) {
      if (event != LogEvent.appended) return;
      if (entry is CutEntry) {
        _judgeCancel?.cancel('goal rewound');
        restoreGoal();
        return;
      }
      if (GoalChangedEntry.matches(entry)) {
        final decoded = GoalChangedEntry.decode(entry as PluginStateEntry);
        goal = decoded.text.isEmpty
            ? null
            : SessionGoal(
                text: decoded.text,
                verdict: decoded.verdict,
                evidence: decoded.evidence);
      }
      if (entry is TurnEndedEntry) {
        // The turn-quality guard: only a completed turn is evidence. The
        // judge runs off-completion; its own failures are silent.
        if (entry.reason == TurnStopReason.complete && goal != null) {
          _runJudge();
        }
      }
    });
  }

  /// Headless orchestration belongs to the goal owner, including its bound.
  /// A missing bound means continue while the judge reports progress is
  /// needed. The result names which of the ways a run can end this one
  /// was ([GoalRunOutcome]); a cancelled turn (`StopReason.cancelled`, the
  /// session stopping the run) is the run's cancellation, any other early
  /// end is the turn's failure, and the judge is only consulted after a
  /// complete turn.
  ///
  /// A stalled turn — complete, but with no reply and no tool result —
  /// is not judged on its first occurrence: the run sends one explicit
  /// "act now" continuation instead ([emptyTurnContinuation]), bounded so
  /// the next consecutive stall is judged like any other turn and the
  /// verdict decides. The provider layer already retries and fails a
  /// truly empty completion loudly (#127); this is the goal loop's
  /// backstop for a turn that simply did nothing.
  Future<GoalRunResult> runToGoal(
      {required String text,
      required Future<Outcome> Function(String) send,
      required CancelToken cancel,
      int? maxTurns,
      void Function(Outcome)? onTurn}) async {
    if (_loop == null) throw StateError('goal plugin is not mounted');
    if (_runCancel != null) throw StateError('a goal run is already active');
    if (text.trim().isEmpty ||
        text.trim().length > goalMaxTextLength ||
        (maxTurns != null && maxTurns < 1))
      throw ArgumentError('invalid goal or turn bound');
    var turns = 0;
    GoalRunResult cancelled() =>
        GoalRunResult(GoalRunOutcome.cancelled, turns: turns);
    if (cancel.cancelled) return cancelled();
    _runCancel = cancel;
    unawaited(cancel.whenCancelled.then((_) {
      if (identical(_runCancel, cancel)) _judgeCancel?.cancel('goal cancelled');
    }));
    _judgeCancel?.cancel('goal replaced');
    try {
      _writer!(GoalChangedEntry(text: text.trim()));
      var next = text;
      var stalls = 0;
      for (var turn = 0;
          !_closed &&
              !cancel.cancelled &&
              (maxTurns == null || turn < maxTurns);
          turn++) {
        // No judge is in flight until this turn completes and the log
        // says so; a judgment left over from an earlier turn or run must
        // not be read as this turn's.
        _pendingJudgment = null;
        final outcome = await send(next);
        if (cancel.cancelled) return cancelled();
        turns++;
        onTurn?.call(outcome);
        if (outcome.stopReason != StopReason.complete) {
          if (outcome.stopReason == StopReason.cancelled) return cancelled();
          return GoalRunResult(GoalRunOutcome.turnFailed,
              turns: turns,
              detail: outcome.detail.isEmpty
                  ? 'A turn ended with stop reason ${outcome.stopReason.name}; '
                      'the goal was not judged.'
                  : 'A turn ended with stop reason ${outcome.stopReason.name} '
                      '(${outcome.detail}); the goal was not judged.');
        }
        // The judge runs off the turn's completion (mountOn), so it is in
        // flight by the time send returns; none in flight means the goal
        // was cleared or replaced under the run.
        final judgment = await (_pendingJudgment ??
            Future<_Judgment>.value(_Judgment.superseded));
        if (judgment == _Judgment.superseded ||
            _closed ||
            cancel.cancelled ||
            goal?.text != text.trim()) {
          return cancelled();
        }
        stalls = isEmptyTurn(outcome) ? stalls + 1 : 0;
        next = 'Continue working toward the current goal. Last assessment: '
            '${goal?.evidence ?? "not yet achieved"}';
        if (stalls == 1) {
          // The first of two consecutive empty turns: the verdict is
          // left unread — an empty turn gave the judge nothing — and
          // the next input asks for action instead.
          next = emptyTurnContinuation;
          continue;
        }
        if (judgment == _Judgment.failed) {
          return GoalRunResult(GoalRunOutcome.judgeFailed,
              turns: turns,
              detail: 'The goal judge failed or gave no verdict, so nothing '
                  'was judged. Retry once the provider is available.');
        }
        final verdict = goal?.verdict, evidence = goal?.evidence ?? '';
        if (verdict == GoalVerdict.achieved) {
          return GoalRunResult(GoalRunOutcome.achieved, turns: turns);
        }
        if (verdict != GoalVerdict.inProgress) {
          return GoalRunResult(GoalRunOutcome.notAchieved,
              turns: turns,
              detail: 'Judge verdict: '
                  '${verdict == GoalVerdict.uncertain ? 'unclear' : 'none'}'
                  '${evidence.isEmpty ? '' : ' — $evidence'}. '
                  'The goal was not verified.');
        }
      }
      if (_closed || cancel.cancelled) return cancelled();
      final evidence = goal?.evidence ?? '';
      return GoalRunResult(GoalRunOutcome.maxTurns,
          turns: turns,
          detail: 'The turn bound ($maxTurns) was reached while the judge '
              'still reported progress'
              '${evidence.isEmpty ? '' : ': $evidence'}.');
    } finally {
      _runCancel = null;
      _judgeCancel?.cancel('goal run finished');
      // Cancellation can arrive after TurnEnded starts a judge but before
      // send returns. Drain that check (and any replaced check) before the
      // host can unload the plugin. Cancelled provider streams detach their
      // listeners immediately; transport cleanup can finish independently.
      await Future.wait(_judgments.toList());
    }
  }

  /// Each check owns cancellation. A late response from a replaced check can
  /// never change the goal, even when a new goal has identical text.
  void _runJudge() {
    _pendingJudgment = _judgeOnce(_loop!, goal!);
  }

  Future<_Judgment> _judgeOnce(AgentLoop loop, SessionGoal current) {
    final pending = _assess(loop, current);
    _judgments.add(pending);
    unawaited(pending.then((_) => _judgments.remove(pending)));
    return pending;
  }

  Future<_Judgment> _assess(AgentLoop loop, SessionGoal current) async {
    _judgeCancel?.cancel('judgment replaced');
    final cancel = _judgeCancel = CancelToken();
    final run = _runCancel;
    if (run != null) {
      if (run.cancelled) cancel.cancel('goal cancelled');
    }
    try {
      final view = loop.derive();
      final parsed = await judge(
        provider: loop.provider,
        goalText: current.text,
        digest: GoalJudgeDigest.build(view.messages),
        cancel: cancel,
      );
      // Cancellation and replacement are checked before the answer: a null
      // answer under cancellation is the cancellation, not a judge failure.
      if (_closed || cancel.cancelled || run?.cancelled == true) {
        return _Judgment.superseded;
      }
      if (parsed == null) return _Judgment.failed;
      if (goal == null || goal!.text != current.text) {
        return _Judgment.superseded;
      }
      if (goal!.verdict == parsed.verdict &&
          goal!.evidence == parsed.evidence) {
        return _Judgment.unchanged;
      }
      _record(loop, current.text, parsed.verdict, parsed.evidence);
      return _Judgment.verdict;
    } catch (_) {
      return _Judgment.failed;
    } finally {
      cancel.cancel('judgment finished');
    }
  }

  void _record(
      AgentLoop loop, String text, GoalVerdict verdict, String evidence) {
    var trimmed = evidence.trim();
    if (trimmed.length > goalMaxEvidenceLength) {
      trimmed = trimmed.substring(0, goalMaxEvidenceLength);
    }
    _writer!(GoalChangedEntry(
      text: text,
      verdict: verdict,
      evidence: trimmed,
    ));
  }

  /// The user's surface: `/goal` — show, check, clear, or set by free
  /// text. `check` runs the judge once, on demand.
  @override
  List<Command> get commands => terminal == null
      ? const []
      : [
          Command(
            name: 'goal',
            complete: (prefix) => ['status', 'check', 'clear']
                .where((word) => word.startsWith(prefix))
                .toList(),
            description:
                'set, show or clear the session goal (judged after each '
                'completed turn)',
            handler: _goalCommand,
            cancel: () => _judgeCancel?.cancel('goal check cancelled'),
          )
        ];

  Future<void> _goalCommand(String argument) async {
    final loop = _loop;
    final terminal = this.terminal!;
    final args = argument.trim();
    if (args.isEmpty ||
        RegExp(r'^status$', caseSensitive: false).hasMatch(args)) {
      _showGoal(terminal);
      return;
    }
    if (RegExp(r'^clear$', caseSensitive: false).hasMatch(args)) {
      if (loop == null) return;
      final had = goal != null;
      _judgeCancel?.cancel('goal cleared');
      _writer!(const GoalChangedEntry(text: ''));
      terminal.writeln(had ? 'Goal cleared.' : 'No goal set.');
      return;
    }
    if (RegExp(r'^check$', caseSensitive: false).hasMatch(args)) {
      if (loop == null || goal == null) {
        terminal.writeln('No goal to check. Set one with `/goal <text>`.');
        return;
      }
      terminal.writeln('Judging goal…');
      await _judgeOnce(loop, goal!);
      _showGoal(terminal);
      return;
    }
    // Free text is the new goal. Validation matches the entry: non-empty,
    // capped.
    if (loop == null) return;
    final trimmed = args;
    if (trimmed.length > goalMaxTextLength) {
      terminal.writeln('goal text exceeds $goalMaxTextLength chars');
      return;
    }
    _judgeCancel?.cancel('goal replaced');
    _writer!(GoalChangedEntry(text: trimmed));
    _showGoal(terminal);
  }

  void _showGoal(Terminal terminal) {
    final current = goal;
    if (current == null) {
      terminal.writeln(
          'No goal. `/goal <text>` sets one; it is injected into every '
          'request and judged after each completed turn. `/goal clear` '
          'removes it.');
      return;
    }
    final buffer = StringBuffer('Goal: ${current.text}\n');
    if (current.hasVerdict) {
      final mark = switch (current.verdict) {
        GoalVerdict.achieved => 'ACHIEVED',
        GoalVerdict.uncertain => 'UNCERTAIN',
        GoalVerdict.inProgress => 'in progress',
        GoalVerdict.none => '',
      };
      buffer.writeln('  verdict: $mark');
      if (current.evidence.isNotEmpty) {
        buffer.writeln('  evidence: ${current.evidence}');
      }
    } else {
      buffer.writeln('  not judged yet');
    }
    terminal.writeln(buffer.toString());
  }

  /// Detach the judge's in-flight work. The plugin holds no other
  /// resources.
  void dispose() => closeSession();

  @override
  void closeSession() {
    _closed = true;
    final subscription = _subscription;
    if (subscription != null) _loop?.unsubscribe(subscription);
    _subscription = null;
    _judgeCancel?.cancel('plugin closed');
    _runCancel?.cancel('plugin closed');
  }
}
