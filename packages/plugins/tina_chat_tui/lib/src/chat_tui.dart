import 'package:tina_goals/tina_goals.dart';
import 'package:tina_chat/observation.dart';
import 'dart:async';
import 'dart:convert';
import 'package:tina_console/tina_console.dart';
import 'package:tina_engine_2/tina_engine_2.dart';
import 'chat_transcript.dart';
import 'markdown_renderer.dart';
import 'prompt.dart';
import 'timestamp_chat.dart';
import 'clipboard_stub.dart' if (dart.library.io) 'clipboard_io.dart';

/// Transcript presentation driven by the runtime's read-only observations.
/// This view owns chat rows, folds, timestamps and the live model prompt.
/// No UI state is written into the model's messages.
final class ChatView implements ConsoleContribution, ConsoleTranscript {
  ChatView(this.chat, {DateTime Function()? now, this.copyText})
      : _now = now ?? DateTime.now,
        renderer = TimestampChatRenderer(now: now ?? DateTime.now);
  final ChatObservation chat;
  final Future<bool> Function(String text)? copyText;
  MouseTextSelection? _mouseSelection;
  void Function()? _unbindMouse,
      _unbindMouseModal,
      _unbindMouseShortcut,
      _unbindMouseStatus;
  @override
  bool get observesSessionNotices => chat.includesSessionNotices;
  int _tokens = 0;
  GoalChangedEntry? _goal;
  void Function()? _unlisten;
  void Function()? _unlistenState;
  SessionHistorySubscription? _history;
  bool _replaying = false;

  /// Paged transcripts load older entries on demand when scrolling up. Once
  /// the user pages into history, retain every loaded page so PgUp can reach
  /// the session start instead of evicting the oldest rows at the live cap.
  static const int _pagedHistoryLimit = 1 << 30;
  int? _savedHistoryLimit;
  void Function()? _releaseHistory;
  final DateTime Function() _now;
  final TimestampChatRenderer renderer;
  final List<ChatBlock> _blocks = [];
  List<ChatBlock> get blocks => List.unmodifiable(_blocks);
  final _calls = <String, ChatBlock>{};
  final _outputs = <String, String>{};
  final _finished = <String>{};
  // Block positions use the full rendered transcript. The console retains a
  // bounded suffix, so its row indices move whenever scrollback is trimmed.
  final _rows = <int>[];
  final _responseBlocks = <ChatBlock>[];
  final _recordedInputs = <String>{};
  static const _speaker = ChatSpeaker(id: 'assistant', label: 'tina');
  ConsoleContext? _console;
  void Function()? _unbindPrompt, _unbindKey, _unbindModal;
  void Function()? _unbindStatus;
  void Function()? _unbindScrollHint;
  void Function()? _unbindAttention;
  Timer? _ticker;
  int _frame = 0, _width = -1, _height = -1;
  ImageCellSize? _cells;
  int _themeEpoch = -1;
  bool _busy = false;
  int? _selected;
  String _streamed = '', _thinking = '';
  bool _sawThinking = false;
  MarkdownStreamSplitter? _markdown;
  ChatBlock? _preview;
  ChatBlock? _thinkingPreview;
  bool _previewDirty = false;
  bool _thinkingDirty = false;

  /// The streaming prose preview's raw markdown source. Stored instead of
  /// re-rendering on every delta: the preview block's body refreshes on the
  /// 160 ms ticker (like the reasoning preview), so a long response re-renders
  /// at most ~6x/second instead of once per streamed chunk.
  String _pendingSource = '';

  /// Blocks are dropped from the front once their rendered rows sit entirely
  /// beyond the console region's retained scrollback. [kRegionHistoryCap]
  /// rows is what [ScrollingTextRegion] keeps; the margin covers the window
  /// itself and rebuild slack, so pruning never touches anything paintable.
  static const int _pruneMarginRows = 400;
  int _renderedRows = 0, _trailingBlankRows = 0;
  final _sources = Expando<String>('markdown-source');
  final _images = Expando<ConsoleImage>('chat-image');
  final _blockIds = Expando<String>('history-block');
  int? _entrySeq;
  int _entryBlockIndex = 0;
  MarkdownStyle get _style => MarkdownStyle.fromChatTheme(
      _console?.screen.theme.chat ?? const Theme.defaults().chat);

  @override
  void attachConsole(ConsoleContext context) {
    detachConsole();
    _console = context;
    _unbindAttention =
        context.bindAttentionPreference(() => chat.terminalAlertsEnabled);
    _unbindStatus = context.bindStatus(_statusLines);
    final selection = _mouseSelection =
        MouseTextSelection(context, copyText: copyText ?? copyChatText);
    _unbindMouse = context.own(context.screen.bindMouseSelection());
    _unbindMouseModal = context.addModal(selection);
    _unbindMouseShortcut = context.bindPointer(selection.handleEvent);
    _unbindMouseStatus = context.bindStatus(selection.status, priority: -20);
    String navigation() {
      final width = context.screen.layout.width;
      if (context.statusSelection.active) {
        return navigationHints(width, action: 'Enter open',
            back: 'chat', extra: ['←→ status', 'Tab / Shift-Tab']);
      }
      if (_selected != null) {
        return navigationHints(width, action: 'Enter fold',
            back: 'chat', extra: ['↑↓ block', 'PgUp/PgDn page']);
      }
      if (context.input.focusManager?.isCycling == true) {
        return navigationHints(width, action: 'Enter focus',
            back: 'cancel', extra: ['Tab / Shift-Tab panel', 'Arrows move']);
      }
      return [
        '/ commands', '/settings', 'Ctrl+G panels',
        if (context.statusSelection.hasSegments) 'F5 status',
        'Drag to copy', 'Alt/Option+↑↓ line', 'PgUp/PgDn page',
      ].join(' · ');
    }
    _unbindScrollHint = context.bindStatus(
        () => [
              RenderLine(runs: [
                RenderRun(navigation(), context.screen.theme.chat.dim)
              ])
            ],
        priority: 1000);
    _unbindPrompt = context.bindPrompt(
        () => renderConversationPrompt(
            ConversationPrompt(
                conversationId: '',
                model: chat.model,
                busy: _busy,
                shell:
                    conversationInputPrefixLength(context.input.draftText) > 0,
                focused: true,
                newLines: context.chat.newWhileScrolled),
            context.screen,
            width: context.screen.input.bounds.width,
            animationFrame: _frame),
        hiddenInputPrefixLength: conversationInputPrefixLength);
    _unbindKey = context.bindShortcut((event) {
      final lineRows = _lineScrollRows(event);
      if (lineRows != 0 && context.input.focusManager?.isCycling == true) {
        return false;
      }
      final focused = context.input.focusManager?.focused;
      final panelOwnsNavigation = focused is PanelInputTarget &&
          focused.inputMode == PanelInputMode.commands;
      if (!context.isCompleting && !panelOwnsNavigation) {
        final rows = switch (event) {
          ArrowKey(direction: ArrowDirection.pageUp) =>
            -context.chat.usableHeight,
          ArrowKey(direction: ArrowDirection.pageDown) =>
            context.chat.usableHeight,
          _ => lineRows,
        };
        if (rows != 0) {
          context.chat.scrollBy(rows);
          context.refreshInput();
          return true;
        }
      }
      if (event is! ControlKey || event.code != ControlCode.ctrlB) return false;
      final indexes = _foldable;
      if (indexes.isEmpty) return true;
      _selected = indexes.last;
      _paintSelection();
      context.refreshStatus();
      return true;
    });
    _unbindModal = context.addModal(_TranscriptModal(this));
    final previousHistoryRequest = context.chat.onHistoryRequested;
    void requestHistory() {
      if (_history != null) {
        final chat = _console?.chat;
        if (chat != null) {
          _savedHistoryLimit ??= chat.historyLimit;
          chat.historyLimit = _pagedHistoryLimit;
        }
        if (_history!.hasEarlier) _history!.loadEarlier();
      }
      previousHistoryRequest?.call();
    }

    context.chat.onHistoryRequested = requestHistory;
    _releaseHistory = () {
      if (identical(context.chat.onHistoryRequested, requestHistory))
        context.chat.onHistoryRequested = previousHistoryRequest;
    };
    _ticker = Timer.periodic(const Duration(milliseconds: 160), (_) {
      if (!_busy) return;
      if (_thinkingDirty && _thinkingPreview != null) {
        _thinkingDirty = false;
        _thinkingPreview!.updateReasoning(_clean(_thinking), ongoing: true);
        _changed(_thinkingPreview!);
      }
      if (_previewDirty && _preview != null && _pendingSource.isNotEmpty) {
        _previewDirty = false;
        _preview!.body = renderMarkdown(_clean(_pendingSource), _style);
        _changed(_preview!);
      }
      _frame++;
      context.refreshInput();
    });
    _resetProjection();
    _observe();
    _busy = chat.events.running;
    _unlistenState = context.own(chat.events.listenChanges(() {
      _busy = chat.events.running;
      _paintUsage();
      _console?.refreshInput();
    }));
    repaintConsole();
  }

  /// Subscribe to the observation stream. Called once at attach and again
  /// after a rewind lands live: the fresh subscription replays the active
  /// prefix (a rewound log's discarded tail is filtered out of replay), so
  /// the transcript shows the rewound conversation, not the removed one.
  void _observe() {
    _unlisten?.call();
    _unlisten = null;
    _history = null;
    void receive(SessionObservationEvent event) {
      switch (event) {
        case ObservedReset():
          _resetProjection();
        case ObservedEntry():
          entry(event.entry, event.event);
        case ObservedActivity():
          observe(event.activity);
        case ObservedModel():
          watch(event.event);
      }
    }

    final console = _console;
    if (console == null) return;
    final source = chat.events;
    if (source is PagedSessionObservation) {
      final history = source.listenRecent(receive,
          limit: console.chat.usableHeight.clamp(16, 128),
          batchReplay: _batchReplay);
      _history = history;
      _unlisten = console.own(history.close);
      // Metadata-only tail pages may contain fewer than one screen of text.
      // Fetch another page only until the visible window is filled.
      for (var pages = 1;
          pages < 4 &&
              history.hasEarlier &&
              console.chat.contentRows < console.chat.usableHeight;
          pages++) {
        history.loadEarlier();
      }
    } else {
      _batchReplay(() => _unlisten = console.own(source.listen(receive)));
    }
  }

  void _batchReplay(void Function() replay) {
    final console = _console;
    if (console == null) return;
    final folds = <String, bool>{
      for (final block in _blocks)
        if (block.canFold && _blockIds[block] != null)
          _blockIds[block]!: block.folded,
    };
    final selected = _selected == null ? null : _blockIds[_blocks[_selected!]];
    console.screen.frame(() {
      _replaying = true;
      try {
        replay();
      } finally {
        _replaying = false;
      }
      _selected = null;
      for (var i = 0; i < _blocks.length; i++) {
        final block = _blocks[i];
        final id = _blockIds[block];
        if (folds[id] case final folded?) block.folded = folded;
        if (id != null && id == selected) _selected = i;
      }
      _busy = chat.events.running;
      _rebuild();
      _paintUsage();
      console.refreshInput();
    });
  }

  void _resetProjection() {
    _selected = null;
    _blocks.clear();
    _rows.clear();
    _renderedRows = _trailingBlankRows = 0;
    _calls.clear();
    _outputs.clear();
    _finished.clear();
    _recordedInputs.clear();
    _tokens = 0;
    _goal = null;
    _streamed = _thinking = '';
    _sawThinking = false;
    _responseBlocks.clear();
    _preview = _thinkingPreview = null;
    _markdown = null;
    _pendingSource = '';
    _previewDirty = _thinkingDirty = false;
    if (!_replaying) _console?.chat.resetAfterClear();
  }

  /// Drop blocks whose rows can never be painted again.
  ///
  /// The region keeps at most [kRegionHistoryCap] scrollback rows above the
  /// visible window, so once a block's rendered rows end more than
  /// [_pruneMarginRows] rows before the region's retained start, no scroll,
  /// resize or rebuild can ever show it again — but its body, raw markdown
  /// source and decoded image stay reachable through [_blocks] forever. This
  /// releases them. The live tail (streaming previews, open tool calls, the
  /// current turn) is never pruned; [_rows] and [_responseBlocks] are trimmed
  /// in lockstep with [_blocks].
  void _pruneUnpaintableBlocks() {
    final console = _console;
    if (console == null || _blocks.isEmpty) return;
    // Rows the region has already dropped from its own history. Negative when
    // everything still fits — nothing to prune then.
    final unpaintable =
        _renderedRows - _trailingBlankRows - console.chat.contentRows;
    final pruneRows = unpaintable - _pruneMarginRows;
    if (pruneRows <= 0) return;
    // Never touch the tail: the streaming previews, any block still in the
    // current turn's response set, and the block the cursor sits on.
    final protected = <ChatBlock>{
      if (_preview != null) _preview!,
      if (_thinkingPreview != null) _thinkingPreview!,
      ..._responseBlocks,
      if (_selected != null) _blocks[_selected!],
      for (final entry in _calls.entries)
        if (!_finished.contains(entry.key)) entry.value,
    };
    var dropped = 0;
    while (dropped + 1 < _rows.length &&
        _rows[dropped + 1] <= pruneRows &&
        !protected.contains(_blocks[dropped])) {
      dropped++;
    }
    if (dropped == 0) return;
    final droppedBlocks = _blocks.sublist(0, dropped).toSet();
    _blocks.removeRange(0, dropped);
    _rows.removeRange(0, dropped);
    _responseBlocks.removeWhere(droppedBlocks.contains);
    if (_selected != null) _selected = _selected! - dropped;
    renderer.follow(_blocks.first, null);
    for (final block in droppedBlocks) {
      _sources[block] = null;
      _images[block] = null;
    }
    for (final id in _calls.keys.toList()) {
      if (droppedBlocks.contains(_calls[id])) _calls.remove(id);
    }
  }

  void watch(WatchEvent event) {
    if (_console == null) return;
    switch (event) {
      case SawText(:final text):
        _flushThinking();
        _streamed += text;
        _pushMarkdown(text);
      case SawThinking(:final text, :final startsBlock):
        if (startsBlock) _flushThinking(complete: false);
        _flushMarkdown();
        if (text.isEmpty) break;
        _thinking += text;
        _sawThinking = true;
        if (_thinkingPreview == null) {
          final block =
              ChatBlock.reasoning(_speaker, _clean(_thinking), ongoing: true);
          _thinkingPreview = block;
          _add(block);
        } else {
          _thinkingDirty = true;
        }
      case SawThinkingEnd(:final complete):
        _flushThinking(complete: complete);
      case SawNotice(:final text):
        writeNotice(text);
      default:
        break;
    }
  }

  void _pushMarkdown(String text) {
    if (text.isEmpty) return;
    final splitter = _markdown ??= MarkdownStreamSplitter();
    for (final source in splitter.push(text)) {
      _completeProse(source);
    }
    if (splitter.hasPending) {
      if (_preview == null) {
        _preview = _prose(splitter.pending);
      } else {
        _sources[_preview!] = splitter.pending;
      }
      _pendingSource = splitter.pending;
      _previewDirty = true;
    }
  }

  ChatBlock? _prose(String text, {DateTime? at}) {
    if (text.trim().isEmpty) return null;
    final block =
        ChatBlock.prose(_speaker, renderMarkdown(_clean(text), _style));
    _sources[block] = text;
    _responseBlocks.add(block);
    _add(block, at: at);
    return block;
  }

  void _completeProse(String text) {
    final preview = _preview;
    _preview = null;
    final changed = _previewDirty ||
        preview != null &&
            (text != _pendingSource || _sources[preview] != text);
    _previewDirty = false;
    _pendingSource = '';
    if (preview == null) {
      _prose(text);
    } else {
      _sources[preview] = text;
      preview.body = renderMarkdown(_clean(text), _style);
      if (changed) _changed(preview);
    }
  }

  void _flushMarkdown() {
    final rest = _markdown?.flush();
    _markdown = null;
    if (rest != null) _completeProse(rest);
  }

  void _flushThinking({bool complete = true}) {
    if (_thinking.isEmpty) return;
    final preview = _thinkingPreview;
    _thinkingPreview = null;
    _thinkingDirty = false;
    if (preview == null) {
      _add(
          ChatBlock.reasoning(_speaker, _clean(_thinking), complete: complete));
    } else {
      preview.updateReasoning(_clean(_thinking), complete: complete);
      _changed(preview);
    }
    _thinking = '';
  }

  /// Authoritative completion reconciles transient deltas; replay takes the
  /// same path, including imported tool calls and reasoning.
  void entry(SessionEntry entry, LogEvent event) {
    _entrySeq = entry.seq;
    _entryBlockIndex = 0;
    try {
      _entry(entry, event);
    } finally {
      _entrySeq = null;
    }
  }

  void _entry(SessionEntry entry, LogEvent event) {
    final at =
        DateTime.tryParse(entry.toJson()['at'] as String? ?? '')?.toLocal();
    if (entry is CutEntry) {
      // Live: rebuild from the active prefix (replay filters the removed
      // tail, so a fresh subscription is the rewound transcript). Replayed
      // markers never arrive — replay skips them — so this cannot loop.
      if (event == LogEvent.appended) {
        _resetProjection();
        _observe();
        _add(ChatBlock.notice(_speaker,
            'Rewound · filesystem effects of earlier tool calls are not undone.'));
      }
      _console?.refreshInput();
      return;
    }
    if (entry is ContextClearedEntry) {
      _blocks.clear();
      _rows.clear();
      _renderedRows = _trailingBlankRows = 0;
      _calls.clear();
      _finished.clear();
      _recordedInputs.clear();
      _responseBlocks.clear();
      _thinking = '';
      _thinkingPreview = null;
      _thinkingDirty = false;
      _sawThinking = false;
      _streamed = '';
      _preview = null;
      _previewDirty = false;
      _pendingSource = '';
      _markdown = null;
      if (!_replaying) {
        _console?.chat.resetAfterClear();
        _console?.chat.repaint();
      }
    } else if (entry is TurnStartedEntry) {
      _busy = event == LogEvent.appended;
    } else if (entry is InputRecordedEntry) {
      if (!_replaying && event == LogEvent.appended) {
        // A new submission returns to live conversation. Keep the viewport
        // anchored only while browsing an existing response; otherwise the
        // user's own message can be appended below an invisible live tail.
        _mouseSelection?.cancel();
        _console?.chat.scrollToTail();
      }
      _recordedInputs.add(entry.turnId);
      _add(ChatBlock.user(_clean(entry.text)), at: at);
    } else if (entry is MessageAppendedEntry) {
      final message = entry.message;
      if (message.role == Role.assistant) {
        _flushThinking(
            complete:
                message.reasoning.isEmpty || message.reasoning.last.complete);
        if (!_sawThinking) {
          for (final thought in message.reasoning) {
            _add(
                ChatBlock.reasoning(_speaker, _clean(thought.text),
                    complete: thought.complete),
                at: at);
          }
        }
        final text =
            message.content.whereType<TextBlock>().map((b) => b.text).join();
        if (_streamed.isEmpty) {
          _prose(text, at: at);
        } else if (text.startsWith(_streamed)) {
          _pushMarkdown(text.substring(_streamed.length));
          _flushMarkdown();
        } else {
          // A completion can correct its streamed draft. Replace only that
          // draft, preserving notices and tool rows inserted alongside it.
          _blocks.removeWhere(_responseBlocks.contains);
          _markdown = null;
          _preview = null;
          _previewDirty = false;
          _pendingSource = '';
          _rebuild();
          _prose(text, at: at);
        }
        _streamed = '';
        _sawThinking = false;
        _responseBlocks.clear();
      } else if (!_recordedInputs.contains(entry.turnId) &&
          !message.isSynthetic) {
        final text =
            message.content.whereType<TextBlock>().map((b) => b.text).join();
        if (text.isNotEmpty) _add(ChatBlock.user(_clean(text)), at: at);
      }
      for (final block in message.content) {
        if (block is ToolUseBlock) {
          // Provider IDs need only identify a call within its exchange.
          if (_finished.remove(block.id)) _calls.remove(block.id);
          _call(ToolUse.fromBlock(block), at: at);
        }
        if (block is ToolResultBlock) {
          _finish(
              block.toolUseId,
              ToolResult(block.content,
                  isError: block.isError, images: block.images),
              at: at);
        }
        if (block is ImageBlock) {
          _image(block,
              speaker:
                  message.role == Role.assistant ? _speaker : ChatSpeaker.you,
              at: at);
        }
      }
    } else if (entry is PluginStateEntry &&
        entry.pluginId == 'tina/shell' &&
        entry.stateKey == 'transcript' &&
        entry.schemaVersion == 1 &&
        event == LogEvent.replay) {
      // `!` shell output is live session notices; the durable transcript entry
      // makes it part of resumed history too, once, when replayed.
      final lines = entry.value?['lines'];
      if (lines is List) {
        for (final line in lines) {
          if (line is String) _writeNotice(line, at: at);
        }
      }
    } else if (GoalChangedEntry.matches(entry)) {
      try {
        _goal = GoalChangedEntry.decode(entry as PluginStateEntry);
      } catch (_) {
        _goal = null;
      }
      _paintUsage();
    } else if (entry is UsageRecordedEntry) {
      _paintUsage();
    } else if (entry is TurnEndedEntry) {
      _tokens += entry.usage.inputTokens +
          entry.usage.outputTokens +
          entry.usage.cacheCreationInputTokens +
          entry.usage.cacheReadInputTokens;
      _flushThinking(complete: entry.reason == TurnStopReason.complete);
      _flushMarkdown();
      _streamed = '';
      _responseBlocks.clear();
      _sawThinking = false;
      _busy = false;
      _paintUsage();
      if (event == LogEvent.appended &&
          entry.reason != TurnStopReason.cancelled) {
        _console?.requestAttention();
      }
    }
    if (!_replaying) _console?.refreshInput();
  }

  void observe(ToolActivity event) {
    final call = event.call;
    if (_finished.contains(call.id)) return;
    final block = _call(call);
    switch (event) {
      case ToolStarted():
        block.status = 'running';
        _changed(block);
      case ToolProgress(:final status):
        block.status = _clean(status);
        _changed(block);
      case ToolOutput(:final text):
        final old = _outputs[call.id] ?? '';
        if (old.length < 65536) {
          _outputs[call.id] = _bound(old + _clean(text));
        }
      case ToolFinished(:final result):
        _finish(call.id, result);
    }
  }

  ChatBlock _call(ToolUse call, {DateTime? at}) =>
      _calls.putIfAbsent(call.id, () {
        _flushThinking();
        _flushMarkdown();
        final block = ChatBlock.toolCall(_speaker,
            subject: _clean(_describe(call)), status: 'waiting');
        _add(block, at: at);
        return block;
      });

  String _describe(ToolUse call) {
    try {
      return chat.events.describe(call)?.summary ?? _subject(call);
    } catch (_) {
      // A broken description must never hide the actual call or stop a turn.
      return _subject(call);
    }
  }

  void _finish(String id, ToolResult result, {DateTime? at}) {
    if (!_finished.add(id)) return;
    final block = _calls[id];
    if (block == null) return;
    final output = _outputs.remove(id) ?? '';
    final text = _clean(
        result.content.length >= output.length ? result.content : output);
    final timing = _timing(result.elapsed);
    var display = text;
    if (result.isError) {
      try {
        final object = jsonDecode(text);
        if (object is Map && object['message'] is String) {
          display = [
            object['message'],
            if (object['recovery'] is String) 'Recovery: ${object['recovery']}',
          ].join('\n');
        }
      } catch (_) {}
    }
    final why = display
        .split('\n')
        .map((s) => s.trim())
        .firstWhere((s) => s.isNotEmpty, orElse: () => '');
    block.status = [
      result.isError ? 'failed' : 'ok',
      if (timing.isNotEmpty) timing,
      if (result.isError && why.isNotEmpty)
        why.length > 60 ? '${why.substring(0, 59)}…' : why,
    ].join(' · ');
    block.body =
        display.trim().isEmpty ? const [] : plainLines(_bound(display));
    _changed(block);
    for (final image in result.images) {
      _image(image, at: at);
    }
  }

  void _image(ImageBlock image,
      {ChatSpeaker speaker = _speaker, DateTime? at}) {
    ConsoleImage? decoded;
    try {
      decoded = ConsoleImage.decode(base64Decode(image.data));
    } catch (_) {/* A malformed attachment must not stop the turn. */}
    final block = ChatBlock.notice(
        speaker,
        decoded == null
            ? 'Image unavailable · ${_clean(image.mimeType)}'
            : 'Image · ${_clean(image.mimeType)} · ${decoded.width}×${decoded.height}');
    if (decoded != null) _images[block] = decoded;
    _add(block, at: at);
  }

  @override
  void writeNotice(String text) => _writeNotice(text);

  void _writeNotice(String text, {DateTime? at}) {
    _flushThinking();
    _flushMarkdown();
    // A notice about an ONGOING status (same leading segment, before
    // an em dash) updates the previous such line instead of stacking:
    // a retry ladder that reports "attempt 7/16" every few seconds
    // must read as one live status, not a transcript flood.
    final key = _noticeKey(text);
    if (key != null) {
      for (var i = _blocks.length - 1; i >= 0; i--) {
        final block = _blocks[i];
        if (block.kind != ChatBlockKind.notice) break;
        if (_noticeKey(block.subject) == key) {
          _blocks[i] = ChatBlock.notice(_speaker, _clean(text));
          return;
        }
      }
    }
    _add(ChatBlock.notice(_speaker, _clean(text)), at: at);
  }

  /// The ongoing-status key of a notice: its text before the first
  /// em dash when the dash exists (transport-backoff ladder and
  /// friends), null for one-off notices.
  static String? _noticeKey(String text) {
    final dash = text.indexOf('—');
    return dash <= 0 ? null : text.substring(0, dash).trim();
  }

  void _add(ChatBlock block, {DateTime? at}) {
    if (_entrySeq != null)
      _blockIds[block] = '$_entrySeq:${_entryBlockIndex++}';
    renderer.stamp(block, at ?? _now());
    renderer.follow(block, _blocks.lastOrNull);
    _blocks.add(block);
    final console = _console;
    if (console != null && !_replaying) {
      console.screen.frame(() {
        final chat = console.chat;
        if (_blocks.length > 1) {
          chat.writeln();
          _renderedRows++;
        }
        _rows.add(_renderedRows);
        final lines = _render(block);
        _renderedRows += lines.length;
        _trailingBlankRows = _countTrailingBlanks(lines);
        for (final line in lines) {
          chat.writeLine(RegionLine(line.text,
              bar: line.bar ?? _style.base, image: line.image));
        }
      });
      _pruneUnpaintableBlocks();
    }
  }

  List<RegionLine> _render(ChatBlock block) {
    final lines = <RegionLine>[
      for (final line in renderer.render(
          block,
          RenderContext(
              width: _console!.chat.bounds.width,
              theme: _console!.screen.theme)))
        if (line.isBlank)
          const RegionLine('')
        else
          _serialize(line,
              identical(block, _selected == null ? null : _blocks[_selected!])),
    ];
    final image = _images[block];
    final console = _console!;
    final cells = console.screen.imageCellSize;
    if (image != null && cells != null) {
      final width = console.chat.bounds.width;
      final gutter = width > TimestampChatRenderer.stampWidth + 2
          ? TimestampChatRenderer.stampWidth + 1
          : 1;
      if (width > gutter) {
        final raster = image.fit(
            columns: width - gutter,
            rows: (console.chat.usableHeight - 2).clamp(1, 20),
            cells: cells);
        lines.addAll([
          for (var row = 0; row < raster.rows; row++)
            RegionLine(' ', image: ImageRow(raster, row, column: gutter)),
        ]);
      }
    }
    return lines;
  }

  RegionLine _serialize(RenderLine line, bool selected) {
    final serialized =
        serializeLine(line, _style, styled: _console!.screen.ansi.useColor);
    return RegionLine(serialized.text,
        bar: selected
            ? _console!.screen.theme.border.selection
            : serialized.bar);
  }

  void _changed(ChatBlock block) {
    if (_console == null || _replaying) return;
    if (_blocks.isNotEmpty &&
        identical(_blocks.last, block) &&
        _rows.length == _blocks.length) {
      final chat = _console!.chat;
      final oldContentRows = _renderedRows - _rows.last - _trailingBlankRows;
      final from = chat.contentRows - oldContentRows;
      final lines = _render(block);
      _renderedRows = _rows.last + lines.length;
      _trailingBlankRows = _countTrailingBlanks(lines);
      // Locate the old block from the retained tail. A saved retained-row
      // index becomes stale when appends trim history; using it would keep
      // the old paragraph and append its updated text as a second copy.
      chat.rewriteFrom(from, lines);
    } else {
      _rebuild();
    }
  }

  void _rebuild() {
    if (_console == null || _replaying) return;
    final lines = <RegionLine>[];
    renderer.group(_blocks);
    _rows.clear();
    for (final block in _blocks) {
      if (lines.isNotEmpty) lines.add(const RegionLine(''));
      _rows.add(lines.length);
      lines.addAll(_render(block));
    }
    _renderedRows = lines.length;
    _trailingBlankRows = _countTrailingBlanks(lines);
    _console!.chat.rewriteFrom(0, lines);
    _width = _console!.chat.bounds.width;
    _height = _console!.chat.usableHeight;
    _cells = _console!.screen.imageCellSize;
    _themeEpoch = _console!.screen.themeEpoch;
    _pruneUnpaintableBlocks();
  }

  @override
  void repaintConsole() {
    final console = _console;
    if (console == null) return;
    if (console.chat.isDetached) {
      _width = -1;
      return;
    }
    // Rendered rows bake theme SGR into RegionLines, so a theme change needs a
    // re-render (rebuild), not just a re-emit of the cached lines.
    final themeEpoch = console.screen.themeEpoch;
    if (_width != console.chat.bounds.width ||
        _height != console.chat.usableHeight ||
        _cells != console.screen.imageCellSize ||
        _themeEpoch != themeEpoch) {
      _width = console.chat.bounds.width;
      _height = console.chat.usableHeight;
      _cells = console.screen.imageCellSize;
      _themeEpoch = themeEpoch;
      _rebuild();
    }
    _paintUsage();
    console.refreshInput();
  }

  void _paintUsage() {
    if (_replaying) return;
    final goal = chat.events.snapshot['goal'];
    if (goal is Map) {
      try {
        _goal =
            GoalChangedEntry.fromJson(Map<String, dynamic>.from(goal), '', 0);
      } on FormatException {
        _goal = null;
      }
    }
    _console?.refreshStatus();
  }

  List<RenderLine> _statusLines() {
    final console = _console;
    if (console == null) return const [];
    final tokens = chat.sessionTokens ?? _tokens;
    final estimated = chat.sessionEstimatedTokens;
    final theme = console.screen.theme.chat;
    final tokenCap = chat.tokenCap;
    final fraction = tokenCap > 0 ? (tokens + estimated) / tokenCap : 0.0;
    final goal = _goal;
    return [
      if (goal != null && goal.text.isNotEmpty)
        RenderLine(runs: [
          RenderRun('goal: ', theme.dim),
          RenderRun(
              [
                if (goal.verdict == GoalVerdict.achieved) '✓',
                if (goal.verdict == GoalVerdict.uncertain) '?',
                goal.text,
                if (goal.verdict == GoalVerdict.uncertain &&
                    goal.evidence.isNotEmpty)
                  '· ${goal.evidence}',
              ].join(' '),
              null)
        ]),
      if (chat.showSessionId && chat.sessionId != null)
        RenderLine(runs: [
          RenderRun('session ', theme.dim),
          RenderRun(chat.sessionId!, null)
        ]),
      RenderLine(align: StatusAlign.right, runs: [
        if (fraction >= 1)
          RenderRun('SPEND LIMIT TRIPPED', theme.red)
        else ...[
          RenderRun('Σ ${formatInteger(tokens)}', theme.dim),
          if (estimated > 0)
            RenderRun(' +~${formatInteger(estimated)} est', theme.yellow),
          if (tokenCap > 0)
            RenderRun(
                ' / ${formatInteger(tokenCap)} · ${(fraction * 100).round()}%',
                fraction >= .9
                    ? theme.red
                    : fraction >= .75
                        ? theme.yellow
                        : theme.dim),
        ],
      ]),
    ];
  }

  List<int> get _foldable => [
        for (var i = 0; i < _blocks.length; i++)
          if (_blocks[i].canFold) i
      ];
  void _paintSelection() {
    _rebuild();
    if (_selected != null && _selected! < _rows.length) {
      final chat = _console?.chat;
      if (chat != null) {
        final retainedStart =
            _renderedRows - _trailingBlankRows - chat.contentRows;
        chat.scrollRowIntoView(_rows[_selected!] - retainedStart);
      }
    }
  }

  bool _key(InputEvent event) {
    if (_selected == null || _console?.isReadingKey == true) return false;
    if (event is EscapeKey ||
        event == ControlKey(ControlCode.ctrlB) ||
        event == ControlKey(ControlCode.ctrlC)) {
      _selected = null;
      _rebuild();
      _console?.refreshStatus();
      return true;
    }
    final lineRows = _lineScrollRows(event);
    if (lineRows != 0) {
      _console!.chat.scrollBy(lineRows);
      _console!.refreshInput();
      return true;
    }
    final indexes = _foldable;
    var at = indexes.indexOf(_selected!);
    if (event is ArrowKey) {
      if (event.direction == ArrowDirection.up) at--;
      if (event.direction == ArrowDirection.down) at++;
      if (event.direction == ArrowDirection.pageUp ||
          event.direction == ArrowDirection.pageDown) {
        final chat = _console!.chat;
        chat.scrollBy(event.direction == ArrowDirection.pageUp ? -chat.usableHeight : chat.usableHeight);
        return true;
      }
      if (indexes.isNotEmpty)
        _selected = indexes[at.clamp(0, indexes.length - 1)];
    } else if (event == ControlKey(ControlCode.enter) ||
        event is CharInput && event.text == ' ') {
      _blocks[_selected!].folded = !_blocks[_selected!].folded;
    }
    _paintSelection();
    return true;
  }

  @override
  void detachConsole() {
    _releaseHistory?.call();
    _releaseHistory = null;
    _history = null;
    _unlistenState?.call();
    _unlistenState = null;
    _unlisten?.call();
    _unlisten = null;
    _ticker?.cancel();
    _ticker = null;
    _unbindPrompt?.call();
    _unbindKey?.call();
    _unbindModal?.call();
    _unbindPrompt = null;
    _unbindKey = null;
    _unbindModal = null;
    _selected = null;
    _unbindStatus?.call();
    _unbindStatus = null;
    _mouseSelection?.close();
    _mouseSelection = null;
    _unbindMouse?.call();
    _unbindMouse = null;
    _unbindMouseModal?.call();
    _unbindMouseModal = null;
    _unbindMouseShortcut?.call();
    _unbindMouseShortcut = null;
    _unbindMouseStatus?.call();
    _unbindMouseStatus = null;
    _unbindScrollHint?.call();
    _unbindScrollHint = null;
    _unbindAttention?.call();
    _unbindAttention = null;
    final savedHistoryLimit = _savedHistoryLimit;
    if (savedHistoryLimit != null) {
      _console?.chat.historyLimit = savedHistoryLimit;
      _savedHistoryLimit = null;
    }
    _console = null;
    _width = -1;
  }
}

int _countTrailingBlanks(List<RegionLine> lines) {
  var count = 0;
  for (var i = lines.length - 1; i >= 0 && lines[i].text.isEmpty; i--) {
    count++;
  }
  return count;
}

// Shortcut policy belongs to this UI plugin. Up/Down without Option/Alt
// remains editor history, and Ctrl combinations retain their own meaning.
int _lineScrollRows(InputEvent event) => switch (event) {
      ScrollEvent(:final up) => up ? -1 : 1,
      ArrowKey(direction: ArrowDirection.up, hasAlt: true, hasCtrl: false) =>
        -1,
      ArrowKey(direction: ArrowDirection.down, hasAlt: true, hasCtrl: false) =>
        1,
      _ => 0,
    };

final class _TranscriptModal extends ModalSurface {
  _TranscriptModal(this.owner);
  final ChatView owner;
  @override
  bool get isActive =>
      owner._selected != null && owner._console?.isReadingKey != true;
  @override
  bool handleEvent(InputEvent event) => owner._key(event);
}

String _clean(String text) => text
    .replaceAll(RegExp(r'\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)'), '')
    .replaceAll(RegExp(r'\x1b\[[0-?]*[ -/]*[@-~]'), '')
    .replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f-\x9f]'), '');
String _bound(String text) {
  final capped = text.length > 65536
      ? '${text.substring(0, 65536)}\n… (truncated at 65536 chars)'
      : text;
  final lines = capped.split('\n');
  return lines.length > 200
      ? '${lines.take(200).join('\n')}\n… (${lines.length - 200} more lines)'
      : capped;
}

String _timing(Duration? elapsed) {
  if (elapsed == null || elapsed <= Duration.zero) return '';
  final ms = elapsed.inMilliseconds;
  if (ms < 1000) return '${ms}ms';
  if (ms < 60000) return '${(ms / 1000).toStringAsFixed(1)}s';
  return '${elapsed.inMinutes}m ${elapsed.inSeconds % 60}s';
}

String _subject(ToolUse call) {
  final name = call.name, input = call.input;
  final detail = switch (name) {
    'bash' => input['command'],
    'exec' =>
      '${input['program'] ?? input['executable'] ?? "(unknown program)"} ${input['args'] ?? []}',
    'read' || 'write' || 'edit' => input['filePath'],
    'glob' || 'grep' => input['pattern'] == null
        ? null
        : '${input['pattern']}${input['path'] == null ? '' : ' in ${input['path']}'}',
    'search' => input['symbol'],
    _ => input.entries
        .where((e) => e.value != null)
        .map((e) => '${e.key}=${e.value}')
        .join(' '),
  };
  return detail == null || detail == '' ? name : '$name · $detail';
}
